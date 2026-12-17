defmodule BuildAgent.ImageBaker do
  @moduledoc """
  Bakes Firecracker VM images for workspace pools from an image manifest.

  Triggered after a successful backend release build for umbrella projects.
  Parses `image-manifest.yml`, stages binaries and the backend tarball,
  then calls Fusebox to produce a content-addressed ext4 image.

  """

  require Logger

  alias BuildAgent.HostDaemonClient
  alias BuildAgent.ImageManifest

  @build_root "/build"
  @releases_dir "/build/releases"
  @binary_cache "/var/cache/build-agent/binaries"
  @host_image_dir "/var/lib/firecracker/images"

  @doc """
  Decide whether image baking is required for this build.

  Baking is skipped unless the commit diff touches `image-manifest.yml`,
  `packages`, or a path under one of the manifest's `watch:` prefixes.
  """
  def bake_needed?(build) do
    project_dir = Path.join(@build_root, build.project_slug)

    case get_changed_paths(build, project_dir) do
      :all -> true
      paths -> affects_image?(paths, manifest_watch(project_dir))
    end
  end

  @doc "True when any of `changed_paths` affects the workspace image."
  @spec affects_image?([String.t()], [String.t()]) :: boolean()
  def affects_image?(changed_paths, watch_prefixes) do
    Enum.any?(changed_paths, fn path ->
      path in ["image-manifest.yml", "packages"] or
        Enum.any?(watch_prefixes, &String.starts_with?(path, &1))
    end)
  end

  defp manifest_watch(project_dir) do
    with {:ok, yaml} <- File.read(Path.join(project_dir, "image-manifest.yml")),
         {:ok, manifest} <- ImageManifest.parse(yaml) do
      manifest.watch
    else
      _ -> []
    end
  end

  @doc """
  Bake workspace images for the configured variants.

  Returns `:ok` if baking succeeds (or is skipped), `{:error, reason}` otherwise.
  """
  def bake_images(build) do
    variant = build.workspace_image_variant || "base"

    cond do
      not bake_needed?(build) ->
        Logger.info("Image bake skipped: no changes to workspace image sources")
        :ok

      true ->
        do_bake_images(build, variant)
    end
  end

  defp do_bake_images(build, variant) do
    project_dir = Path.join(@build_root, build.project_slug)
    manifest_path = Path.join(project_dir, "image-manifest.yml")

    if not File.exists?(manifest_path) do
      Logger.info("No image-manifest.yml found, skipping image bake")
      :ok
    else
      with {:ok, manifest} <- ImageManifest.parse_file(manifest_path),
           {:ok, layers} <- ImageManifest.resolve_variant(manifest, variant),
           :ok <- stage_backend_tarball(build, project_dir, layers),
           :ok <- ensure_binaries(layers, project_dir) do
        Logger.info("Baking workspace image: variant=#{variant}, base=#{manifest.base}")
        bake_rootfs(build, manifest, variant, layers)
      else
        {:error, reason} ->
          Logger.error("Image bake failed: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  # --- Private ---

  defp get_changed_paths(build, project_dir) do
    # B-738: diff across the artifact's whole commit range, not `<sha>~1..<sha>`.
    #
    # The old single-commit diff assumed one commit per build. When pushes
    # batch — routine at agentic push velocity — it saw only the LAST commit's
    # paths, so a bake could be skipped even though an earlier commit in the
    # same build touched the image inputs. `CommitRange` degrades to `:all`
    # (bake) whenever the range is unknown or truncated, preserving the
    # conservative fail-safe this function has always had.
    project_dir
    |> BuildAgent.CommitRange.resolve(
      build.source_ref,
      previous_ready_sha: BuildAgent.PgWriter.previous_ready_source_ref(build.project_slug)
    )
    |> BuildAgent.CommitRange.changed_paths_or_all()
  end

  defp stage_backend_tarball(build, project_dir, layers) do
    backend_layer = Enum.find(layers, &(&1.name == "backend"))

    if is_nil(backend_layer) do
      Logger.info("No backend layer found, skipping tarball staging")
      :ok
    else
      # Find the backend tarball built earlier in the pipeline
      backend_name = build.backend_release_name || "backend"
      tarball = "#{@releases_dir}/#{build.project_slug}_#{backend_name}_#{build.version}.tar.gz"

      if not File.exists?(tarball) do
        Logger.warning("Backend tarball not found: #{tarball}")
        :ok
      else
        # The manifest's backend layer names where it expects the tarball
        # (a file overlay ending in backend-release.tar.gz); default: repo root.
        dest_rel =
          backend_layer.files
          |> Enum.find_value(fn f ->
            if String.ends_with?(f.dest, "backend-release.tar.gz"), do: f.dest
          end) || "backend-release.tar.gz"

        dest = Path.join(project_dir, dest_rel)
        File.mkdir_p!(Path.dirname(dest))
        File.cp!(tarball, dest)

        Logger.info("Staged backend tarball: #{tarball} -> #{dest}")
        :ok
      end
    end
  end

  defp ensure_binaries(layers, _project_dir) do
    binaries = ImageManifest.all_binaries(layers)

    failures =
      Enum.flat_map(binaries, fn binary ->
        cache_path = binary_cache_path(binary)

        cond do
          cache_valid?(cache_path) ->
            Logger.debug("Binary cache hit: #{binary.name}")
            []

          true ->
            case download_binary(binary, cache_path) do
              :ok -> []
              {:error, reason} -> [{binary.name, reason}]
            end
        end
      end)

    case failures do
      [] -> :ok
      _ -> {:error, {:binary_downloads_failed, failures}}
    end
  end

  # Cache hit only when the file exists AND is non-empty. Avoids re-using
  # a previously-poisoned cache entry that download_binary couldn't clean
  # (e.g. process killed mid-write).
  defp cache_valid?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size, type: :regular}} when size > 0 -> true
      _ -> false
    end
  end

  defp binary_cache_path(%{url: url, name: name}) do
    hash = :crypto.hash(:sha256, inspect(url)) |> Base.encode16(case: :lower)
    Path.join(@binary_cache, "#{name}-#{hash}")
  end

  defp download_binary(binary, cache_path) do
    url = ImageManifest.resolve_abi_value(binary.url, :musl)

    if is_nil(url) do
      Logger.warning("No download URL for binary #{binary.name}")
      {:error, :no_url}
    else
      File.mkdir_p!(@binary_cache)
      Logger.info("Downloading binary: #{binary.name} from #{url}")

      tmp_path = cache_path <> ".part"

      result =
        Req.get(url,
          redirect: true,
          retry: :transient,
          max_retries: 3,
          receive_timeout: 120_000,
          into: File.stream!(tmp_path)
        )

      case result do
        {:ok, %Req.Response{status: status}} when status in 200..299 ->
          case File.stat(tmp_path) do
            {:ok, %File.Stat{size: size}} when size > 0 ->
              File.rename!(tmp_path, cache_path)
              File.chmod!(cache_path, 0o755)
              Logger.info("Downloaded binary: #{binary.name} (#{size} bytes) -> #{cache_path}")
              :ok

            _ ->
              _ = File.rm(tmp_path)
              Logger.error("Empty/missing binary after download: #{binary.name}")
              {:error, :empty_download}
          end

        {:ok, %Req.Response{status: status}} ->
          _ = File.rm(tmp_path)
          Logger.error("Download failed for #{binary.name}: HTTP #{status}")
          {:error, {:http_status, status}}

        {:error, exception} ->
          _ = File.rm(tmp_path)
          Logger.error("Download error for #{binary.name}: #{Exception.message(exception)}")
          {:error, {:transport, exception}}
      end
    end
  end

  defp bake_rootfs(build, manifest, variant, layers) do
    # Build a content-addressed ext4 image via Fusebox
    # The image hash is derived from manifest + variant + layers + tarball
    image_hash = compute_image_hash(build, manifest, variant, layers)
    image_path = Path.join(@host_image_dir, "#{build.project_slug}-#{variant}-#{image_hash}.ext4")

    cond do
      # Skip if image already exists (idempotency)
      File.exists?(image_path) ->
        Logger.info("Image already exists, skipping bake: #{image_path}")
        {:ok, image_path}

      is_nil(get_local_fusebox_node(build)) ->
        Logger.error("No Fusebox node available for image baking")
        {:error, "no fusebox node"}

      true ->
        do_bake_rootfs(build, manifest, variant, layers, image_hash, image_path)
    end
  end

  defp do_bake_rootfs(build, manifest, variant, layers, image_hash, image_path) do
    fusebox_node = get_local_fusebox_node(build)

    bake_opts = %{
      project_slug: build.project_slug,
      variant: variant,
      manifest: manifest,
      layers: layers,
      output_path: image_path,
      base_image: manifest.base,
      size_mb: variant_size(manifest, variant)
    }

    Logger.info("Calling Fusebox.Image.bake on #{fusebox_node}")

    # Route via HostDaemonClient.relay_rpc so calls land on the right
    # Fusebox node when the build agent isn't co-located with the target
    # (matches the rest of the build_agent's Fusebox call style).
    case HostDaemonClient.relay_rpc(
           [fusebox_node: fusebox_node],
           Fusebox.Image,
           :bake,
           [bake_opts],
           300_000
         ) do
      {:ok, ^image_path} ->
        Logger.info("Image baked successfully: #{image_path}")
        # Register as BuildArtifact for content-addressed tracking
        register_image_artifact(build, image_path, image_hash)
        {:ok, image_path}

      {:ok, {:ok, ^image_path}} ->
        # relay_rpc wraps a bare {:ok, _} from the remote in another {:ok, _}; unwrap.
        Logger.info("Image baked successfully: #{image_path}")
        register_image_artifact(build, image_path, image_hash)
        {:ok, image_path}

      {:ok, {:error, reason}} ->
        Logger.error("Fusebox image bake failed: #{inspect(reason)}")
        {:error, reason}

      {:error, reason} ->
        Logger.error("Fusebox image bake RPC failed: #{inspect(reason)}")
        {:error, "fusebox rpc failed: #{inspect(reason)}"}

      other ->
        Logger.error("Fusebox image bake unexpected response: #{inspect(other)}")
        {:error, {:unexpected_rpc_response, other}}
    end
  end

  # Content hash for the baked image. Inputs that affect the rootfs go in;
  # variant-specific size goes in (so dev/base/etc. don't collide if they
  # share layers but differ in disk size). Use `term_to_binary(_,
  # [:deterministic])` for stable serialization across BEAM versions —
  # `inspect/1` is a debug format, not a hashing format.
  defp compute_image_hash(build, manifest, variant, layers) do
    content = %{
      base: manifest.base,
      size_mb: variant_size(manifest, variant),
      variant: variant,
      layers: Enum.map(layers, & &1.name),
      backend_tarball: backend_tarball_hash(build)
    }

    :sha256
    |> :crypto.hash(:erlang.term_to_binary(content, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  defp backend_tarball_hash(build) do
    backend_name = build.backend_release_name || "backend"
    tarball = "#{@releases_dir}/#{build.project_slug}_#{backend_name}_#{build.version}.tar.gz"

    if File.exists?(tarball) do
      File.read!(tarball) |> :crypto.hash(:sha256) |> Base.encode16(case: :lower)
    else
      ""
    end
  end

  defp variant_size(manifest, variant_name) do
    case Enum.find(manifest.variants, &(&1.name == variant_name)) do
      %{size_mb: size} when is_integer(size) -> size
      _ -> manifest.size_mb || 1024
    end
  end

  defp get_local_fusebox_node(build) do
    targets = List.wrap(build.targets)

    case Enum.find(targets, &(&1.server_name == build.server_name)) do
      %{fusebox_node: node} -> node
      _ -> BuildAgent.HostDaemonClient.default_node()
    end
  end

  defp register_image_artifact(build, image_path, image_hash) do
    alias BuildAgent.ArtifactRegistration

    {primary_target, primary_server, _additional_servers} =
      BuildAgent.BuildTargets.split(build)

    # additional_servers is INTENTIONALLY [] — the image was just baked
    # on the build host and only the primary_server actually has the
    # file on disk. Tagging every target as present optimistically
    # makes the OpsCenter actuator's `check_artifact_present` pre-flight
    # pass for the peer (which doesn't have the file), so swap_start_new
    # RPCs into Fusebox return `:artifact_not_on_disk` indefinitely while
    # the actuator's `dispatch_distribution` self-heal is bypassed.
    # Same fix as build_pipeline.ex:359 — see that comment for history.
    opts =
      %{
        project_slug: build.project_slug,
        source_path: image_path,
        build_server_name: primary_server,
        source_ref: image_hash,
        source_branch: build.branch,
        additional_servers: []
      }
      |> BuildAgent.BuildTargets.maybe_put_fusebox_node(primary_target[:fusebox_node])

    case ArtifactRegistration.register_successful_build(opts) do
      {:ok, _hash} ->
        Logger.info("Registered image artifact: #{image_hash}")

      {:error, reason} ->
        Logger.warning("Image artifact registration failed: #{inspect(reason)}")
    end
  rescue
    err ->
      Logger.warning("Image artifact registration crashed: #{Exception.message(err)}")
  end
end
