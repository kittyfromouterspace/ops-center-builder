defmodule BuildAgent.BuildPipeline do
  @moduledoc """
  Executes the build pipeline for a project release.

  Steps:
    1. Clone repository, hard-reset to the exact target SHA, clean untracked
    2. Install/update dependencies (mix deps.get) + prune removed deps
    3. Compile the project (MIX_ENV=prod mix compile)
    4. Build assets (mix assets.deploy)
    5. Clean broken symlinks
    6. Build release (MIX_ENV=prod mix release)
    7. Verify the release (non-zero erts/beams — no ENOSPC-truncated artifact —
       and no app bundled that isn't in the resolved dep tree)
    8. Package tarball

  Each step updates the BuildTracker with progress and streams
  output to the OpsCenter callback URL.
  """

  require Logger

  alias BuildAgent.ArtifactRegistration
  alias BuildAgent.BuildTracker
  alias BuildAgent.OpsCenterClient
  alias BuildAgent.Profiles.Common
  alias BuildAgent.Sandbox
  alias BuildAgent.SecureFile
  alias BuildAgent.TagVerification
  alias OpsCenter.Runtime.SshKey
  alias OpsCenter.Runtime.Toolchain

  # B-5125: where deploy keys, ssh aliases and git URL rewrites live on the build VM.
  @ssh_dir "/root/.ssh"
  @gitconfig "/root/.gitconfig"

  @build_root "/build"
  @releases_dir "/build/releases"
  @host_image_dir "/var/lib/firecracker/images"

  # asdf tool versions used on the build VM (B-2384: keep in lockstep with
  # the forge's Provisioner defaults and ops_center's build VM pins).
  @asdf_erlang_version "29.1.2"
  @asdf_elixir_version "1.20.5-otp-29"
  @asdf_nodejs_version "22.23.2"

  # Rust toolchain for from-source Rustler NIFs. Pinned + installed via rustup
  # (musl host) into the persistent sidecar (@build_root), handled like asdf
  # handles Erlang/Elixir. Alpine 3.21's apk rust (1.83) can't parse
  # edition2024 manifests, which current crate trees need. Bump here when a
  # project's crate tree raises the minimum rustc.
  @rust_version "1.97.1"
  @cargo_home "#{@build_root}/.cargo"
  @rustup_home "#{@build_root}/.rustup"

  # Root of the asdf installs the toolchain step manages.
  @asdf_dir "/root/.asdf"
  @asdf_installs_dir "#{@asdf_dir}/installs"
  # Base for the per-Elixir MIX_HOMEs (`Toolchain.mix_home/2`): on the sidecar.
  @mix_home_base "#{@build_root}/.mix"

  @build_steps ~w(clone cron_file toolchain cache_heal deps compile preflight assets clean_symlinks release verify_release tarball image_bake beam_tarball cleanup)

  @doc "The pipeline's step names, in order (telemetry and tests)."
  def build_steps, do: @build_steps

  @doc "Run the full build pipeline for the given build ID."
  def run(build_id) do
    Logger.info("Starting build pipeline for #{build_id}")
    BuildTracker.update_build(build_id, %{status: :building})

    with {:ok, build} <- BuildTracker.get_build(build_id),
         _ = push_telemetry(build, "build", "pipeline_started", %{steps: @build_steps}),
         {:ok, build} <- step(build, "clone", &clone_or_pull/1),
         {:ok, build} <- maybe_verify_source_step(build),
         {:ok, build} <-
           step(build, "cron_file", &cron_file_step(&1, project_dir(&1.project_slug))),
         {:ok, build} <- step(build, "toolchain", &profile_toolchain_step/1),
         {:ok, build} <- step(build, "cache_heal", &heal_truncated_build_cache/1),
         {:ok, build} <- step(build, "deps", &deps_step/1),
         {:ok, build} <- step(build, "compile", &compile_step/1),
         {:ok, build} <- step(build, "preflight", &preflight_step/1),
         {:ok, build} <- step(build, "assets", &assets_step/1),
         {:ok, build} <- step(build, "clean_symlinks", &clean_symlinks_step/1),
         {:ok, build} <- step(build, "release", &release_step/1),
         {:ok, build} <- step(build, "verify_release", &verify_step/1),
         {:ok, build} <- step(build, "tarball", &tarball_step/1),
         {:ok, build} <-
           maybe_bake_image_step(build),
         {:ok, build} <- step(build, "beam_tarball", &beam_tarball_step/1),
         {:ok, build} <- step(build, "cleanup", &cleanup_old_releases/1) do
      # Option 3 cutover: build agent's responsibility ENDS at "produce a
      # registered BuildArtifact". The reconciler (in OpsCenter) decides
      # whether to swap a VM and tells Fusebox to do it via apply_version.
      # Bake the .ext4 synchronously so the file is fully written when we
      # register, then register and exit.
      BuildTracker.update_build(build.id, %{status: :building, step: "register_artifact"})
      progress(build, :building, "Build completed, registering artifact")

      bake_and_register(build)
    else
      {:error, reason} ->
        Logger.error("Build #{build_id} failed: #{inspect(reason)}")

        BuildTracker.update_build(build_id, %{
          status: :failed,
          error: to_string(reason),
          completed_at: DateTime.utc_now()
        })

        case BuildTracker.get_build(build_id) do
          {:ok, build} -> progress(build, :failed, to_string(reason))
          _ -> :ok
        end
    end
  end

  # B-4874: a release build is built only from a tag signed by a key the
  # installation trusts. Runs right after clone, before any of the source's
  # own code (deps, compile hooks) can run. Builds without `verify_tag` skip it.
  defp maybe_verify_source_step(%{verify_tag: tag} = build) when is_binary(tag) and tag != "" do
    step(build, "verify_source", &verify_source(&1, project_dir(&1.project_slug)))
  end

  defp maybe_verify_source_step(build), do: {:ok, build}

  @doc false
  def verify_source(%{verify_tag: tag} = build, dir) when is_binary(tag) and tag != "" do
    case TagVerification.verify(dir, tag, build.source_ref || "", build.allowed_signers) do
      {:ok, %{signer: signer}} ->
        progress(build, :building, "==> #{tag} is signed by #{signer}")
        BuildTracker.update_build(build.id, %{tag_signer: signer})

      {:error, reason} ->
        {:error, "release tag #{tag} refused: #{format_tag_error(reason)}"}
    end
  end

  def verify_source(build, _dir), do: {:ok, build}

  @doc """
  B-43: metadata read from the checkout that rides on the artifact
  registration: the normalised `.opscenter/cron.yml` (nil = the commit has
  none). The key is always present, so OpsCenter records "no file" too.
  """
  def artifact_metadata(build), do: %{cron_file: Map.get(build, :cron_file)}

  @doc """
  B-43: reads and validates `.opscenter/cron.yml` from the checkout, before
  any of the app's own code runs. The normalised file (nil when there is none)
  rides on the build to the artifact registration; an invalid file fails the
  build.
  """
  def cron_file_step(build, dir) do
    case BuildAgent.CronFile.read(dir) do
      {:ok, file} ->
        if file,
          do:
            progress(
              build,
              :building,
              "==> #{BuildAgent.CronFile.path()}: #{length(file["jobs"])} cron(s)"
            )

        BuildTracker.update_build(build.id, %{cron_file: file})

      {:error, msg} ->
        {:error, msg}
    end
  end

  defp format_tag_error({:git_failed, out}), do: "git failed: #{out}"
  defp format_tag_error(reason), do: to_string(reason)

  # Bare-metal projects (e.g. Fusebox) do not run inside a Firecracker
  # VM, so there is no .ext4 to bake or boot. The reconciler invokes
  # `Fusebox.ControlPlane.apply_version_bare_metal/3` which extracts
  # the tarball and restarts the systemd unit. Skip image_bake for
  # those projects entirely.
  defp maybe_bake_image_step(%{deploy_mode: :bare_metal} = build) do
    Logger.info("Bare-metal build: skipping image_bake step (slug=#{build.project_slug})")
    {:ok, build}
  end

  defp maybe_bake_image_step(build), do: step(build, "image_bake", &bake_images/1)

  # --- Stack profile dispatch (B-4732) -------------------------------------
  # Elixir stacks keep the original Mix pipeline untouched; every other
  # stack routes each step to its Profiles.* implementation. Step NAMES
  # stay constant across stacks (telemetry/callbacks see one pipeline).

  defp profile_toolchain_step(build) do
    if BuildAgent.Profiles.Common.elixir_stack?(build) do
      ensure_toolchain(build)
    else
      BuildAgent.Profiles.Toolchain.ensure(build)
    end
  end

  defp deps_step(build) do
    if BuildAgent.Profiles.Common.elixir_stack?(build) do
      install_deps(build)
    else
      BuildAgent.Profiles.Deps.install(build)
    end
  end

  defp compile_step(build) do
    if BuildAgent.Profiles.Common.elixir_stack?(build) do
      compile(build)
    else
      BuildAgent.Profiles.Compile.run(build)
    end
  end

  defp preflight_step(build) do
    if BuildAgent.Profiles.Common.elixir_stack?(build) do
      preflight_binaries(build)
    else
      {:ok, build}
    end
  end

  defp assets_step(build) do
    if BuildAgent.Profiles.Common.elixir_stack?(build) do
      build_assets(build)
    else
      BuildAgent.Profiles.Assets.run(build)
    end
  end

  defp clean_symlinks_step(build) do
    if BuildAgent.Profiles.Common.elixir_stack?(build) do
      clean_symlinks(build)
    else
      {:ok, build}
    end
  end

  defp release_step(build) do
    if BuildAgent.Profiles.Common.elixir_stack?(build) do
      build_release(build)
    else
      {:ok, build}
    end
  end

  defp verify_step(build) do
    if BuildAgent.Profiles.Common.elixir_stack?(build) do
      verify_release(build)
    else
      BuildAgent.Profiles.Verify.run(build)
    end
  end

  defp tarball_step(build) do
    if BuildAgent.Profiles.Common.elixir_stack?(build) do
      create_tarball(build)
    else
      BuildAgent.Profiles.Package.create(build)
    end
  end

  defp beam_tarball_step(build) do
    if BuildAgent.Profiles.Common.elixir_stack?(build) do
      create_beam_tarball(build)
    else
      {:ok, build}
    end
  end

  # Build agent's only post-build job: register a `:ready` BuildArtifact
  # in OpsCenter. The reconciler picks it up and tells Fusebox to deploy.
  #
  # For VM projects: bake the prebaked base + tarball into an ext4 and
  # register the .ext4. The bake is synchronous so the file is fully on
  # disk when we register.
  #
  # For bare-metal projects: skip image bake entirely. Register the
  # tarball itself as the artifact (`<hash>.tar.gz`). The reconciler
  # will tell Fusebox to extract this tarball directly into /opt/<slug>
  # and `systemctl restart <slug>`.
  defp bake_and_register(%{deploy_mode: :bare_metal} = build) do
    fusebox_node =
      BuildAgent.HostDaemonClient.default_node()

    case stage_release_tarball(build, fusebox_node) do
      {:ok, host_tarball} ->
        register_artifact_safe(build, host_tarball, fusebox_node, extension: "tar.gz")

        BuildTracker.update_build(build.id, %{
          status: :completed,
          step: nil,
          completed_at: DateTime.utc_now()
        })

        progress(
          build,
          :building,
          "Bare-metal artifact registered (tarball); reconciler will deploy"
        )

        :ok

      {:error, reason} ->
        Logger.error("Bare-metal tarball staging failed: #{inspect(reason)}")

        BuildTracker.update_build(build.id, %{
          status: :failed,
          error: "Tarball staging failed: #{inspect(reason)}",
          completed_at: DateTime.utc_now()
        })

        progress(build, :failed, "Tarball staging failed: #{inspect(reason)}")
    end
  end

  # B-120: VM projects register the small release TARBALL as the artifact
  # (~100 MB) instead of baking a multi-GB `.ext4` here on the build host. The
  # reconciler distributes the tarball and Fusebox assembles the bootable image
  # on each TARGET host from that host's daily-prebaked base (which already
  # carries the project's packages, rebuilt + cross-copied nightly by
  # prebake-images). This kills the per-deploy 8 GB cross-server copy that
  # livelocked large projects.
  #
  # `:legacy_ext4_bake` is an operator rollback switch: set it true to fall back
  # to the old build-host ext4 bake if the tarball path misbehaves mid-cutover.
  defp bake_and_register(build) do
    fusebox_node =
      BuildAgent.HostDaemonClient.default_node()

    if Application.get_env(:build_agent, :legacy_ext4_bake, false) do
      bake_and_register_ext4(build, fusebox_node)
    else
      bake_and_register_tarball(build, fusebox_node)
    end
  end

  defp bake_and_register_tarball(build, fusebox_node) do
    case stage_release_tarball(build, fusebox_node) do
      {:ok, host_tarball} ->
        BuildTracker.update_build(build.id, %{step: "register_artifact"})

        register_artifact_safe(build, host_tarball, fusebox_node, extension: "tar.gz")

        BuildTracker.update_build(build.id, %{
          status: :completed,
          step: nil,
          completed_at: DateTime.utc_now()
        })

        progress(build, :building, "Artifact registered (tarball); reconciler will deploy")
        :ok

      {:error, reason} ->
        Logger.error("Tarball staging failed: #{inspect(reason)}")

        BuildTracker.update_build(build.id, %{
          status: :failed,
          error: "Tarball staging failed: #{inspect(reason)}",
          completed_at: DateTime.utc_now()
        })

        progress(build, :failed, "Tarball staging failed: #{inspect(reason)}")
    end
  end

  defp bake_and_register_ext4(build, fusebox_node) do
    case bake_image(build, fusebox_node) do
      {:ok, ext4_path} ->
        BuildTracker.update_build(build.id, %{step: "register_artifact"})

        register_artifact_safe(build, ext4_path, fusebox_node)

        BuildTracker.update_build(build.id, %{
          status: :completed,
          step: nil,
          completed_at: DateTime.utc_now()
        })

        progress(build, :building, "Artifact registered; reconciler will deploy")
        :ok

      {:error, reason} ->
        Logger.error("Image bake failed: #{inspect(reason)}")

        BuildTracker.update_build(build.id, %{
          status: :failed,
          error: "Image bake failed: #{inspect(reason)}",
          completed_at: DateTime.utc_now()
        })

        progress(build, :failed, "Image bake failed: #{inspect(reason)}")
    end
  end

  # Stage the build VM's local tarball to the Fusebox host so the
  # subsequent `register_artifact` RPC sees a path it can validate
  # (Fusebox.FS.validate_path only allows /var/lib/firecracker/...).
  # Returns the host-side path the registration should use as
  # source_path. Mirrors what `bake_image` does for the ext4 path.
  defp stage_release_tarball(build, fusebox_node) do
    slug = build.project_slug
    tarball_filename = "#{slug}_#{build.version}.tar.gz"
    local_tarball = Path.join(@releases_dir, tarball_filename)
    host_tarball = Path.join(["/var/lib/firecracker/releases", slug, tarball_filename])

    unless fusebox_node in Node.list() do
      Node.connect(fusebox_node)
      Process.sleep(100)
    end

    case stage_tarball_to_host(fusebox_node, local_tarball, host_tarball, slug) do
      :ok -> {:ok, host_tarball}
      {:error, _} = err -> err
    end
  end

  # Synchronous image-inject via Fusebox.Deploy.run with skip_pool_refresh.
  # Returns {:ok, output_image_path} on success — the .ext4 is fully
  # written to disk on the Fusebox host by the time this returns.
  defp bake_image(build, fusebox_node) do
    slug = build.project_slug

    tarball_filename = "#{slug}_#{build.version}.tar.gz"
    # Path on the build VM (where this code runs).
    local_tarball = Path.join(@releases_dir, tarball_filename)
    # Path the Fusebox host can read. Fusebox's FS guard only allows
    # paths under /var/lib/firecracker/ — `/build/...` (build VM-only)
    # cannot pass `validate_path`, so we MUST move the file to a host
    # path before calling inject. See post-mortem 2026-04-30: option 3
    # cutover dropped the staging step that the legacy handoff did
    # implicitly via fusebox-side scp, leaving every build to fail at
    # `:invalid_path` from `Fusebox.Image.validate_inputs/3`.
    host_tarball =
      Path.join(["/var/lib/firecracker/releases", slug, tarball_filename])

    packages_filename = "#{slug}_#{build.version}.packages"
    local_packages = Path.join(@releases_dir, packages_filename)
    host_packages = Path.join(["/var/lib/firecracker/releases", slug, packages_filename])

    output_image = Path.join(@host_image_dir, "#{slug}_#{build.version}.ext4")
    base_image = Path.join(@host_image_dir, "#{slug}-prebaked.ext4")
    fallback_base = Path.join(@host_image_dir, "runtime-base.ext4")
    env_file = "/etc/firecracker/#{slug}.env"

    inject_opts = [
      base_image: base_image,
      fallback_base_image: fallback_base,
      tarball: host_tarball,
      output_image: output_image,
      env_file: env_file,
      # B-055: grow the rootfs to the project's configured size. Fusebox
      # resizes grow-only (a value <= the base size is a no-op), so passing
      # the default 512 is harmless. Closes the gap where disk_size_mb was
      # carried end-to-end but never resized the image (a large project ran out of disk).
      size_mb: build.disk_size_mb,
      # Skip pool refresh — we're not using the pool model for the
      # main mission VMs; the reconciler triggers VM swaps via
      # Fusebox.ControlPlane.apply_version on its own schedule.
      skip_pool_refresh: true
    ]

    # B-051: only pass packages_file when the local .packages file
    # actually exists. Otherwise stage_file_to_host silently skips it,
    # the host-side path is a dead reference, and Fusebox fails with
    # {:packages_read_failed, :enoent}.
    inject_opts =
      if File.exists?(local_packages) do
        Keyword.put(inject_opts, :packages_file, host_packages)
      else
        inject_opts
      end

    unless fusebox_node in Node.list() do
      Node.connect(fusebox_node)
      Process.sleep(100)
    end

    with :ok <- stage_file_to_host(fusebox_node, local_packages, host_packages, slug),
         :ok <- stage_tarball_to_host(fusebox_node, local_tarball, host_tarball, slug) do
      Logger.info("Baking image on #{fusebox_node}: #{slug} → #{output_image}")

      # 10-minute timeout — image-inject on a fresh prebake can take a few
      # minutes for large projects.
      case dist_rpc(fusebox_node, Fusebox.Deploy, :run, [slug, inject_opts], 600_000,
             retry_on: [:nodedown]
           ) do
        {:ok, %{image: ^output_image}} ->
          {:ok, output_image}

        {:ok, %{image: image}} ->
          # Fusebox returned a different path; trust it.
          {:ok, image}

        {:badrpc, reason} ->
          {:error, {:bake_rpc_failed, reason}}

        {:error, reason} ->
          {:error, reason}

        other ->
          {:error, {:unexpected_bake_response, other}}
      end
    end
  end

  # Stream the build artifact from the build VM to the Fusebox host
  # over BEAM distribution. This replaces the implicit staging that
  # used to happen inside Fusebox.DeployOrchestrator before the option-3
  # cutover. Uses the host's existing `Fusebox.FileTransfer.pull_from_peer`
  # so the bytes stay inside the BEAM cluster (no SSH key needed) and
  # land at a path Fusebox.FS.validate_path will accept
  # (`/var/lib/firecracker/releases/<slug>/<file>`).
  defp stage_tarball_to_host(fusebox_node, local_path, host_path, slug) do
    if File.exists?(local_path) do
      host_dir = Path.dirname(host_path)

      # Read the tarball locally (build VM, ~40-60MB) and ship the
      # binary to the fusebox host as one BEAM-distribution payload.
      # `Fusebox.FileTransfer.pull_from_peer` would have been nicer,
      # but it assumes the source node is itself a fusebox release
      # (RPCs back into Fusebox.FileTransfer.read_chunk/3) — build_agent
      # doesn't bundle that module. Plain `File.write` over RPC is
      # portable: the source side does pure I/O, the destination side
      # uses only OTP's `:file`. The 5-min RPC timeout matches what
      # tarballs of this size need.
      with {:ok, contents} <- File.read(local_path),
           :ok <- ensure_dir_remote(fusebox_node, host_dir),
           :ok <-
             rpc_ok(dist_rpc(fusebox_node, File, :write, [host_path, contents], 300_000)) do
        Logger.info(
          "stage_tarball_to_host: streamed slug=#{slug} bytes=#{byte_size(contents)} to=#{fusebox_node}:#{host_path}"
        )

        :ok
      else
        {:badrpc, reason} ->
          {:error, {:stage_rpc_failed, reason}}

        {:error, _} = err ->
          err
      end
    else
      Logger.warning(
        "stage_tarball_to_host: local tarball missing — slug=#{slug} path=#{local_path}"
      )

      {:error, {:tarball_missing, local_path}}
    end
  end

  defp stage_file_to_host(fusebox_node, local_path, host_path, slug) do
    if File.exists?(local_path) do
      host_dir = Path.dirname(host_path)

      with {:ok, contents} <- File.read(local_path),
           :ok <- ensure_dir_remote(fusebox_node, host_dir),
           :ok <-
             rpc_ok(dist_rpc(fusebox_node, File, :write, [host_path, contents], 60_000)) do
        Logger.info(
          "stage_file_to_host: streamed slug=#{slug} bytes=#{byte_size(contents)} to=#{fusebox_node}:#{host_path}"
        )

        :ok
      else
        {:badrpc, reason} ->
          {:error, {:stage_rpc_failed, reason}}

        {:error, _} = err ->
          err
      end
    else
      Logger.info("stage_file_to_host: local file missing, skipping — path=#{local_path}")
      :ok
    end
  end

  defp ensure_dir_remote(fusebox_node, dir) do
    case dist_rpc(fusebox_node, File, :mkdir_p, [dir], 30_000) do
      :ok -> :ok
      {:badrpc, reason} -> {:error, {:mkdir_rpc_failed, reason}}
      {:error, reason} -> {:error, {:mkdir_failed, reason}}
    end
  end

  # Bake staging + bake run right after a heavy `mix compile` that can starve
  # this node's net-tick, so Fusebox may have momentarily dropped the dist link
  # (60s tick timeout); libcluster reconnects within ~10s. Ensure the link is
  # up (HostDaemonClient.ensure_connected polls ~15s) and retry on a transient
  # :nodedown rather than failing the whole build. Only :nodedown is retried —
  # the staging file ops are idempotent overwrites and Fusebox.Deploy.run is
  # content-addressed/idempotent, but a :timeout may mean the remote op is
  # still running, so it's surfaced as-is rather than re-issued.
  @dist_rpc_retries 5
  # Under build load the link can also go "half-open": build_agent still lists
  # the node as connected (so ensure_connected is satisfied), but the RPC gets
  # no response and returns {:badrpc, :timeout}. A Node.disconnect + reconnect
  # clears that state. Idempotent staging ops (mkdir/File.write) retry on both
  # :nodedown and :timeout; the long, possibly-still-running Fusebox.Deploy.run
  # passes `retry_on: [:nodedown]` so a :timeout isn't re-issued mid-bake.
  @dist_retry_reasons [:nodedown, :timeout]

  defp dist_rpc(node, mod, fun, args, timeout, opts \\ []) do
    retries = Keyword.get(opts, :retries, @dist_rpc_retries)
    retry_on = Keyword.get(opts, :retry_on, @dist_retry_reasons)
    do_dist_rpc(node, mod, fun, args, timeout, retries, retry_on)
  end

  defp do_dist_rpc(node, mod, fun, args, timeout, retries, retry_on) do
    BuildAgent.HostDaemonClient.ensure_connected(node)

    case :rpc.call(node, mod, fun, args, timeout) do
      {:badrpc, reason} when retries > 0 ->
        if reason in retry_on do
          Logger.warning(
            "dist_rpc #{inspect(mod)}.#{fun}/#{length(args)} -> :badrpc #{inspect(reason)}; " <>
              "reconnect+retry (#{retries} left)"
          )

          Node.disconnect(node)
          Process.sleep(2_000)
          do_dist_rpc(node, mod, fun, args, timeout, retries - 1, retry_on)
        else
          {:badrpc, reason}
        end

      other ->
        other
    end
  end

  defp rpc_ok(:ok), do: :ok
  defp rpc_ok({:error, _} = err), do: err
  defp rpc_ok({:badrpc, _} = err), do: err
  defp rpc_ok(other), do: {:error, {:unexpected_rpc_result, other}}

  # Registers the just-built `.ext4` as a content-addressed BuildArtifact
  # in OpsCenter. The `.ext4` lives on the Fusebox host (image-inject
  # runs there); registration is driven by a single typed RPC into
  # `Fusebox.ControlPlane.register_artifact/3` which streams the sha256,
  # copies to the canonical content-addressed path, and verifies.
  #
  # Purely additive — the legacy timestamped image path is left untouched.
  # All errors are logged warnings; the build is already complete from the
  # caller's perspective. Distribution to other servers is Fusebox's job;
  # we tag additional targets optimistically and the reconciler corrects
  # reality if any disagree.
  defp register_artifact_safe(build, source_path, fusebox_node, register_opts \\ []) do
    slug = build.project_slug

    {_primary_target, primary_server, _additional_servers} =
      BuildAgent.BuildTargets.split(build)

    # Prefer the git SHA from the BuildQueue row (build.source_ref) so
    # PromoteIntentOnReadyArtifact can match `intent.desired_source_ref`
    # to the artifact and flip `desired_version` off the placeholder.
    # Fall back to build.version for legacy push-mode builds that pre-date
    # pull-mode and never carried a source_ref.
    #
    # NOTE: `additional_servers` was being passed here so the artifact
    # was tagged present on every target from the moment it
    # registered — but at that point the file ONLY exists on the host
    # we just baked on. The optimistic tag made the OpsCenter
    # reconciler's `check_artifact_present` pre-flight pass for both
    # servers, so it dispatched apply_version to the peer where the
    # file ISN'T, and fusebox failed at copy_base_image. Per
    # observed deploys, every cross-server apply needed a manual fix of
    # present_on_servers + a manual distribute_artifact RPC. The reconciler actuator already has a
    # `Stage 2` self-heal that kicks distribute_artifact when
    # pre-flight returns `:artifact_not_present` — but only if the
    # tag is honest. Drop the optimistic propagation; let
    # distribution land before claiming presence.
    # The artifact is registered on the BUILD HOST — that is where mix release
    # just wrote the tarball. This must be the host this build_agent runs on
    # (SERVER_NAME), NOT the project's first deploy target. When the two
    # differ, registering on the deploy target relays to that host's daemon,
    # where the tarball does not exist → :source_not_found →
    # retries exhausted → swallowed → no artifact_hash → no promotion. The
    # reconciler distributes from the build host to the deploy targets after
    # registration, so registering locally is correct and sufficient.
    build_host = Application.get_env(:build_agent, :server_name) || primary_server

    resolved_source_ref = build.source_ref || build.version

    # B-738: stamp the artifact's own blast radius. Computed here because
    # this is the only point where the checkout, the head SHA and the prior
    # shipped SHA are all in scope. Never raises — an unresolvable range is
    # recorded as unknown rather than failing the build.
    commit_range = resolve_commit_range(build, resolved_source_ref)

    opts =
      %{
        project_slug: slug,
        source_path: source_path,
        build_server_name: build_host,
        source_ref: resolved_source_ref,
        source_branch: build.branch,
        source_ref_from: commit_range.source_ref_from,
        commit_count: commit_range.commit_count,
        changed_paths: commit_range.changed_paths,
        # B-2021: the range's Ticket: trailers (nil = range unknown).
        tickets: commit_range.tickets,
        additional_servers: [],
        # Bare-metal projects register the .tar.gz directly (no image
        # bake). The extension flows through to Fusebox.ControlPlane
        # so the canonical artifact path is `<hash>.tar.gz` instead of
        # the default `<hash>.ext4`. B-120: VM projects do this too now.
        extension: Keyword.get(register_opts, :extension),
        # B-120: tell OpsCenter the artifact kind so the reconciler knows to
        # assemble (tarball) vs direct-boot (image). Derived from the extension.
        artifact_kind: artifact_kind_for(Keyword.get(register_opts, :extension)),
        # B-4874: set only when verify_source accepted the tag.
        release_tag: build.tag_signer && build.verify_tag,
        release_tag_signer: build.tag_signer,
        # B-5263: the app's anonymisation rules at this commit (nil: none).
        anonymise_rules: read_anonymise_rules(build, resolved_source_ref)
      }
      |> Map.merge(artifact_metadata(build))
      # Register on the BUILD HOST's fusebox (where mix release just wrote the
      # tarball — `fusebox_node` is the build-host default, and build_server_name
      # above is the build host), NOT the project's primary DEPLOY target. Using
      # `primary_target[:fusebox_node]` relayed registration to the deploy host,
      # where the tarball does not exist → :source_not_found → swallowed → no
      # artifact_hash → no promotion. Latent while every project's first target
      # happened to be the build host.
      |> BuildAgent.BuildTargets.maybe_put_fusebox_node(fusebox_node)

    # bake_image returned synchronously, so the file is on disk now. Keep
    # the retry-on-source-not-found just in case (e.g. Fusebox restarted
    # between bake and register). :post_copy_verification_failed should
    # never fire under option-3 since nothing else is mutating the file.
    case register_with_retries(opts, _attempts_left = 10, _delay_ms = 500) do
      {:ok, hash} ->
        # Propagate the real sha256 to BuildTracker so QueuePoller can
        # report it back to OpsCenter via mark_build_done.
        BuildTracker.update_build(build.id, %{artifact_hash: hash})
        :ok

      {:error, reason} ->
        Logger.warning("[artifact] registration aborted: #{inspect(reason)} — continuing")
        :ok
    end
  rescue
    err ->
      Logger.warning("[artifact] registration crashed: #{Exception.message(err)} — continuing")

      :ok
  catch
    kind, reason ->
      Logger.warning(
        "[artifact] registration threw #{inspect(kind)} #{inspect(reason)} — continuing"
      )

      :ok
  end

  # Both `:source_not_found` and `:post_copy_verification_failed` are
  # transient race signals against image-inject still writing the source
  # `.ext4`. `:source_not_found` = file not yet there.
  # `:post_copy_verification_failed` = source was being mutated while we
  # hashed + copied. Retry both; everything else is fatal.
  @retry_errors [:source_not_found, :post_copy_verification_failed]

  @doc false
  # B-120: map the registration extension to the OpsCenter BuildArtifact kind.
  # Public for unit testing.
  def artifact_kind_for("tar.gz"), do: "tarball"
  def artifact_kind_for(_), do: "image"

  defp register_with_retries(opts, attempts_left, delay_ms) when attempts_left > 0 do
    case ArtifactRegistration.register_successful_build(opts) do
      {:ok, _} = ok ->
        ok

      {:error, reason} when reason in @retry_errors ->
        Logger.debug(
          "[artifact] #{reason}, retrying in #{delay_ms}ms (#{attempts_left - 1} left)"
        )

        Process.sleep(delay_ms)
        register_with_retries(opts, attempts_left - 1, delay_ms)

      {:error, _} = err ->
        err
    end
  end

  defp register_with_retries(_opts, 0, _delay_ms), do: {:error, :registration_retries_exhausted}

  defp step(build, name, fun) do
    Logger.info("Build #{build.id}: step #{name}")
    {:ok, build} = BuildTracker.update_build(build.id, %{step: name})
    post_live_step(build, name)
    progress(build, :building, "Starting step: #{name}")
    push_telemetry(build, "build", "step_started", %{step: name})

    started_at = System.monotonic_time(:millisecond)

    case fun.(build) do
      {:ok, updated_build} ->
        duration_ms = System.monotonic_time(:millisecond) - started_at
        updated_build = mark_step_completed(updated_build, name, duration_ms)
        push_telemetry(build, "build", "step_completed", %{step: name, duration_ms: duration_ms})

        # B-005: emit [:build_agent, :build, :step] telemetry for local
        # handlers and for the TelemetryForwarder to pick up.
        :telemetry.execute(
          [:build_agent, :build, :step],
          %{duration_ms: duration_ms},
          %{project: build.project_slug, step: String.to_atom(name), outcome: :ok}
        )

        {:ok, updated_build}

      :ok ->
        duration_ms = System.monotonic_time(:millisecond) - started_at
        build = mark_step_completed(build, name, duration_ms)
        push_telemetry(build, "build", "step_completed", %{step: name, duration_ms: duration_ms})

        :telemetry.execute(
          [:build_agent, :build, :step],
          %{duration_ms: duration_ms},
          %{project: build.project_slug, step: String.to_atom(name), outcome: :ok}
        )

        # Re-fetch build in case it was updated
        BuildTracker.get_build(build.id)

      {:error, reason} ->
        duration_ms = System.monotonic_time(:millisecond) - started_at

        push_telemetry(build, "build", "step_failed", %{
          step: name,
          duration_ms: duration_ms,
          error: to_string(reason)
        })

        :telemetry.execute(
          [:build_agent, :build, :step],
          %{duration_ms: duration_ms},
          %{project: build.project_slug, step: String.to_atom(name), outcome: :error}
        )

        {:error, reason}
    end
  end

  # --- Pipeline Steps ---

  defp clone_or_pull(build) do
    project_dir = project_dir(build.project_slug)
    # B-4: git_env carries a per-repo token header when the project clones
    # with GITHUB_TOKEN_<SLUG>; empty otherwise. Only these git commands get it.
    {repo_url, git_env} = clone_source(build)
    git = fn args, cd -> git_cmd(args, cd, build, env_override: git_env) end
    target = checkout_target(build)

    if File.dir?(project_dir) do
      Logger.info("Project dir exists, fetching latest code")

      progress(
        build,
        :building,
        "==> Fetching latest code (branch: #{build.branch}, target: #{target})..."
      )

      with :ok <-
             git.(["remote", "set-url", "--end-of-options", "origin", repo_url], project_dir),
           :ok <- fetch_with_corruption_repair(project_dir, build, git_env),
           :ok <-
             git.(["checkout", "--end-of-options", build.branch, "--"], project_dir),
           :ok <-
             git.(["reset", "--hard", "--end-of-options", target, "--"], project_dir),
           :ok <- git_clean(project_dir, build) do
        :ok
      end
    else
      Logger.info("Cloning #{repo_url}")
      progress(build, :building, "==> Cloning #{build.project_slug}...")
      File.mkdir_p!(@build_root)

      with :ok <-
             git.(["clone", "--", repo_url, build.project_slug], @build_root),
           :ok <-
             git.(["checkout", "--end-of-options", build.branch, "--"], project_dir),
           :ok <-
             git.(["reset", "--hard", "--end-of-options", target, "--"], project_dir) do
        :ok
      end
    end
  end

  # B-781: a build killed mid-`git fetch` leaves ZERO-BYTE object files in
  # `.git/objects`, and git then refuses every later fetch — it sees the object
  # as existing but unreadable:
  #
  #     error: object file .git/objects/7f/2b0deb... is empty
  #     fatal: cannot read existing object info 7f2b0deb...
  #     fatal: fetch-pack: invalid index-pack output
  #
  # Observed 2026-07-29: fusebox recreated the builder VM mid-build (B-726) and
  # left 29 empty objects, one of them the commit being built. Every retry then
  # failed in ~3 SECONDS rather than the usual minutes, forever — a fresh push,
  # the drift poller and the stale-build reaper would all have hit the same
  # wall, because the corruption is in the builder's working state and nothing
  # in the queue can see it. A merged, green change was undeployable for hours.
  #
  # The repair is safe by construction: a real git object is zlib-compressed and
  # is NEVER zero bytes, so an empty file under `.git/objects` is always corrupt
  # and always safe to remove — git refetches whatever it still needs.
  #
  # Sweeping only on failure keeps the happy path free: `find` over a large
  # object store costs real time on every build, and this condition is rare.
  defp fetch_with_corruption_repair(project_dir, build, git_env) do
    case git_cmd(["fetch", "origin"], project_dir, build, env_override: git_env) do
      :ok ->
        :ok

      {:error, _} = err ->
        progress(
          build,
          :building,
          "==> git fetch failed — sweeping zero-byte (corrupt) objects and retrying once (B-781)..."
        )

        Logger.warning("git fetch failed; sweeping corrupt objects and retrying",
          project: build.project_slug
        )

        case run_cmd(
               "find",
               [".git/objects", "-type", "f", "-size", "0", "-delete"],
               project_dir,
               build,
               trusted: true
             ) do
          :ok -> git_cmd(["fetch", "origin"], project_dir, build, env_override: git_env)
          _ -> err
        end
    end
  end

  # B-137: build the EXACT commit the queue row asked for. Pull-mode builds
  # carry `source_ref` (the git SHA the webhook recorded); resetting to it —
  # not to the moving `origin/<branch>` HEAD — guarantees the release content
  # matches the SHA we register as the artifact version. A stale clone left at
  # an OLDER commit (with deps since removed from mix.exs) is exactly how the
  # 2026-06-09 build_agent self-build packaged the removed bandit/plug apps and
  # wedged. Legacy push-mode builds carry no source_ref → fall back to the
  # branch HEAD (the historical behaviour).
  defp checkout_target(build) do
    case build.source_ref do
      ref when is_binary(ref) and ref != "" -> ref
      _ -> "origin/#{build.branch}"
    end
  end

  # B-137: wipe untracked tree junk a stale clone may have left so it cannot
  # leak into the release. `-fd` only — deliberately NO `-x`, so the gitignored
  # sidecar caches the build relies on (`deps/`, `_build`, `assets/node_modules`)
  # survive; stale DEPS are pruned surgically by `mix deps.clean --unused` in
  # install_deps, not by nuking the whole cache (which would force a full
  # dep recompile every build and undo the f32945b caching win).
  defp git_clean(project_dir, build) do
    progress(build, :building, "==> Cleaning untracked files (git clean -fd)...")
    git_cmd(["clean", "-fd"], project_dir, build)
  end

  @doc """
  The URL to clone/fetch: the SSH host alias when the project has a deploy key,
  so clone/fetch use that key without setting GIT_SSH_COMMAND (which would
  affect all git operations).

  B-5125: the keys, aliases and pinned known_hosts are prepared FIRST. They
  used to appear only when the first command's `build_env/1` ran, after this
  decision, so on a fresh builder VM the first build of a private project
  cloned the bare github.com URL and failed (`Host key verification failed`).
  Options (tests): `:ssh_dir`, `:gitconfig`, `:env`.
  """
  def clone_url(build, opts \\ []) do
    prepare_ssh_auth(opts)
    ssh_dir = Keyword.get(opts, :ssh_dir, @ssh_dir)
    deploy_key = Path.join(ssh_dir, "deploy_key_#{build.project_slug}")
    repo_url_with_alias(build.repo_url, build.project_slug, File.exists?(deploy_key))
  end

  @doc """
  B-4: the clone URL and the extra git environment for the project's own
  clone/fetch.

  The deploy key wins (`clone_url/2`, no extra env). Without one, a
  `GITHUB_TOKEN_<SLUG>` (bundle binding on build_agent; slug upper-cased,
  `-` → `_`) makes the clone go over https with an `Authorization` header
  scoped to exactly that repo URL. The header travels in git's environment
  config (`GIT_CONFIG_COUNT`/`_KEY_n`/`_VALUE_n`), so the token is never
  written to disk, never on a command line, and never sent to another repo.
  A non-GitHub repo never gets it. Options as `clone_url/2`.
  """
  def clone_source(build, opts \\ []) do
    url = clone_url(build, opts)
    env = Keyword.get_lazy(opts, :env, &System.get_env/0)
    ssh_dir = Keyword.get(opts, :ssh_dir, @ssh_dir)
    has_key = File.exists?(Path.join(ssh_dir, "deploy_key_#{build.project_slug}"))

    with false <- has_key,
         token when is_binary(token) <- project_github_token(env, build.project_slug),
         {:ok, https} <- github_https_url(build.repo_url) do
      header = "Authorization: Basic " <> Base.encode64("x-access-token:" <> token)

      {https,
       %{
         "GIT_TERMINAL_PROMPT" => "0",
         "GIT_CONFIG_COUNT" => "1",
         "GIT_CONFIG_KEY_0" => "http.#{https}.extraHeader",
         "GIT_CONFIG_VALUE_0" => header
       }}
    else
      _ -> {url, %{}}
    end
  end

  defp project_github_token(env, slug) do
    key = "GITHUB_TOKEN_" <> (slug |> String.upcase() |> String.replace("-", "_"))

    case Map.get(Map.new(env), key) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          token -> token
        end

      _ ->
        nil
    end
  end

  @github_repo ~r{\A(?:git@github\.com:|ssh://git@github\.com/|https://github\.com/)([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?/?\z}

  defp github_https_url(repo_url) when is_binary(repo_url) do
    case Regex.run(@github_repo, repo_url) do
      [_, org, repo] -> {:ok, "https://github.com/#{org}/#{repo}.git"}
      _ -> :error
    end
  end

  defp github_https_url(_), do: :error

  defp prepare_ssh_auth(opts) do
    materialize_deploy_keys(opts)
    setup_github_ssh_auth(opts)
  end

  @doc """
  Any github.com URL shape (`git@github.com:org/repo`, `https://`, `ssh://`,
  with or without `.git`), or a URL already carrying any `github-<name>`
  alias, becomes `git@github-<slug>:org/repo.git` when the project has a
  deploy key; otherwise it is unchanged.
  """
  def repo_url_with_alias(repo_url, _slug, false), do: repo_url

  def repo_url_with_alias(repo_url, slug, true) do
    case Regex.run(@github_repo, repo_url) do
      # B-5: every GitHub shape goes straight to the alias, with .git, so the
      # project's own clone never relies on the global prefix rewrites.
      [_, org, repo] ->
        "git@github-#{slug}:#{org}/#{repo}.git"

      _ ->
        Regex.replace(
          ~r/\Agit@github(?:\.com|-[A-Za-z0-9_.-]+):/,
          repo_url,
          "git@github-#{slug}:"
        )
    end
  end

  # Every target repo builds under the Erlang/Elixir/Node ITS `.tool-versions`
  # pins (shared via `OpsCenter.Runtime.Toolchain`): asdf itself is
  # installed if the cache is fresh, any missing pin is installed, and Hex/rebar
  # exist in that Elixir's MIX_HOME. The pins also go into `build_env/1`, so
  # every command resolves them from any cwd (not just inside the repo).
  @doc "Ensure the asdf Erlang/Elixir/Node toolchain (also used by the nextjs profile)."
  def ensure_toolchain(build) do
    pins = toolchain_pins(build)
    opts = toolchain_opts(build)

    progress(build, :building, "==> Toolchain: #{format_pins(pins)}")

    # B-18: the runtime's one entry point (asdf, pins, Hex/rebar), shared with
    # the coding agent.
    with :ok <- toolchain_step(Toolchain.ensure(pins, opts)),
         :ok <- ensure_rust(build) do
      verify_build_cache(build)
    end
  end

  defp toolchain_opts(build) do
    [
      asdf_dir: @asdf_dir,
      mix_home_base: @mix_home_base,
      env: build_env(build),
      cd: @build_root,
      log: &progress(build, :building, &1),
      run: fn exe, args, opts ->
        Logger.info("Running: #{exe} #{Enum.join(args, " ")}")
        {output, status} = System.cmd(exe, args, opts)
        stream_output(build, output)
        {output, status}
      end
    ]
  end

  defp toolchain_step(:ok), do: :ok

  defp toolchain_step({:error, {"asdf", version, output}}),
    do: {:error, "toolchain: installing asdf #{version} failed: #{tail(output)}"}

  defp toolchain_step({:error, {tool, version, output}}),
    do: {:error, "toolchain: installing #{tool} #{version} failed: #{tail(output)}"}

  defp toolchain_step({:error, {task, output}}),
    do: {:error, "toolchain: mix #{task} failed: #{tail(output)}"}

  defp toolchain_step({:error, output}) when is_binary(output),
    do: {:error, "toolchain: installing asdf failed: #{tail(output)}"}

  defp tail(output), do: String.slice(output, -500, 500)

  defp format_pins(pins),
    do: pins |> Enum.sort() |> Enum.map_join(", ", fn {t, v} -> "#{t} #{v}" end)

  # The pipeline's own versions are only the fallback for a repo that pins
  # nothing; the repo's `.tool-versions` wins per tool.
  @default_pins %{
    "erlang" => @asdf_erlang_version,
    "elixir" => @asdf_elixir_version,
    "nodejs" => @asdf_nodejs_version
  }

  defp toolchain_pins(build), do: project_pins(project_dir(build.project_slug))

  @doc false
  # The pins and the env a build of the repo at `dir` runs under. Public for tests.
  # B-5158: PHP stacks always pin php (default from Profiles.Toolchain), so
  # ASDF_PHP_VERSION is set and the asdf `php` shim resolves; other stacks
  # carry no php pin.
  def project_pins(dir, stack \\ nil)

  def project_pins(dir, stack) when stack in [:laravel, :php_plain] do
    dir
    |> project_pins(nil)
    |> Map.put_new_lazy("php", fn -> BuildAgent.Profiles.Toolchain.php_version(dir) end)
  end

  def project_pins(dir, _stack) do
    dir |> Toolchain.read_pins(@default_pins, package_files: true) |> Map.delete("php")
  end

  @doc false
  def toolchain_env(dir, stack \\ nil),
    do: Toolchain.env(project_pins(dir, stack), mix_home_base: @mix_home_base)

  @doc """
  Stage `pins` through the runtime's asdf toolchain (B-5158: PHP stacks stage
  php, and nodejs when they build assets). Erlang/Elixir stacks use
  `ensure_toolchain/1`.
  """
  def ensure_staged_tools(_build, pins) when map_size(pins) == 0, do: :ok

  def ensure_staged_tools(build, pins) do
    opts = toolchain_opts(build)
    progress(build, :building, "==> Toolchain: #{format_pins(pins)}")

    toolchain_step(Toolchain.ensure(pins, opts))
  end

  # Install/verify the pinned rust toolchain. Rust is a first-class build
  # dependency (from-source Rustler NIFs), handled like asdf
  # handles Erlang/Elixir: musl-native (rustup --default-host musl), pinned,
  # cached on the persistent sidecar so it survives VM recycles. Idempotent — a
  # no-op once the pinned version is present; a ~1-2 min rustup download on a
  # fresh sidecar. apk rust (1.83, Alpine 3.21) stays as a musl fallback but is
  # too old for current crate trees; the rustup toolchain wins on PATH (asdf_path/0).
  defp ensure_rust(build) do
    cargo = Path.join(@cargo_home, "bin/cargo")

    if rust_pinned?(cargo) do
      :ok
    else
      progress(
        build,
        :building,
        "==> Installing Rust #{@rust_version} via rustup (musl host, persisted sidecar)..."
      )

      case install_rust(build) do
        :ok ->
          :ok

        {:error, reason} ->
          # Best-effort: a rustup hiccup must NOT fail builds that don't need
          # rust. A project that DOES need it fails later at `cargo` with a clear
          # error, and the next build retries this install (rust_pinned? = false).
          progress(
            build,
            :building,
            "==> Rust install failed (non-fatal, retries next build): #{reason}"
          )

          :ok
      end
    end
  end

  defp rust_pinned?(cargo) do
    if File.exists?(cargo) do
      case System.cmd(cargo, ["--version"], env: rust_env(), stderr_to_stdout: true) do
        {out, 0} -> String.contains?(out, @rust_version)
        _ -> false
      end
    else
      false
    end
  rescue
    _ -> false
  end

  defp install_rust(build) do
    script = """
    set -e
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs -o /tmp/rustup-init.sh
    sh /tmp/rustup-init.sh -y --no-modify-path --profile minimal \
      --default-toolchain #{@rust_version} --default-host x86_64-unknown-linux-musl
    rm -f /tmp/rustup-init.sh
    #{@cargo_home}/bin/rustc --version
    """

    run_cmd("sh", ["-c", script], @build_root, build, trusted: true)
  end

  defp rust_env do
    [{"CARGO_HOME", @cargo_home}, {"RUSTUP_HOME", @rustup_home}, {"HOME", "/root"}]
  end

  # B-128: the persistent .mix cache (rebar3 escript + Hex archive) lives on the
  # sidecar and was silently ENOSPC-corrupted once (2026-06-09), breaking every
  # build at `compile` with a misleading dep error ("corrupt atom table" /
  # "undefined function rebar3:main/1") — hours of misdirected debugging. Verify
  # the rebar3 escript actually runs; if not, the cache is rotten — regenerate
  # Hex + rebar in place and let the builder self-heal instead of going down.
  # Best-effort: always returns :ok, so the guard can never make a build that
  # would otherwise work fail; a genuinely-broken cache that can't be
  # regenerated still surfaces a clear error at compile.
  defp verify_build_cache(build) do
    mix_home = Toolchain.mix_home(@mix_home_base, toolchain_pins(build))

    case Path.wildcard(Path.join(mix_home, "elixir/*/rebar3")) do
      [rebar3 | _] ->
        case run_cmd(rebar3, ["version"], @build_root, build, trusted: true) do
          :ok ->
            :ok

          {:error, _} ->
            progress(
              build,
              :building,
              "==> Build cache rebar3/Hex corrupt — regenerating (B-128)..."
            )

            _ = run_cmd("mix", ["local.hex", "--force"], @build_root, build, trusted: true)
            _ = run_cmd("mix", ["local.rebar", "--force"], @build_root, build, trusted: true)
            :ok
        end

      [] ->
        :ok
    end
  end

  defp install_deps(build) do
    dir = project_dir(build.project_slug)

    # Force re-fetch of git dependencies that have changed commits in mix.lock
    # since the last build. Mix caches git deps in deps/ and does NOT re-checkout
    # on deps.get even when mix.lock moved — so when the lock advances we must
    # remove deps/<dep> (force a fresh clone at the locked sha) AND its compiled
    # beams under MIX_BUILD_PATH (force a recompile; B-127 fixed the path — the
    # old <project>/_build/prod was a silent no-op leaving stale ops_center in, B-123).
    #
    # CRUCIAL (incremental-build fix): only do this when the locked sha ACTUALLY
    # changed. Doing it unconditionally re-cloned + recompiled ops_center_runtime and
    # every module that compile-depends on it on EVERY build, defeating the
    # persistent _build cache (the whole point of MIX_BUILD_PATH on the sidecar).
    refresh_changed_git_deps(build, dir)

    mirror_git_deps(build, dir)

    progress(build, :building, "==> Installing dependencies...")

    with :ok <- run_cmd("mix", ["deps.get", "--only", "prod"], dir, build) do
      prune_unused_deps(dir, build)
    end
  end

  # Vendored git deps that ship as source (not Hex) and so are subject to the
  # "deps.get won't re-checkout a moved git ref" trap. ops_center_runtime is the
  # in-VM agent every project pulls from `kittyfromouterspace/ops_center_runtime`;
  # recollect is the agent-memory engine ops_center pins by sha (B-243).
  # B-714: drop any app dir in this project's sidecar `_build` that holds a
  # 0-byte `.app` or `.beam`, so Mix recompiles it from source instead of the
  # build failing on it.
  #
  # Why they exist: build_agent uses RECREATE swap semantics (B-057 — the
  # single-writer cache zvol cannot attach to two VMs), so a self-deploy stops
  # the old build VM outright. A `mix compile` in flight at that moment is killed
  # mid-write and leaves truncated files in the SHARED sidecar cache. The next
  # build then dies at dependency checking with `the app file at
  # "…/lib/<dep>/ebin/<dep>.app" is invalid` — which reads like cache corruption
  # and cost a manual `rm -rf` + retrigger every time (twice on 2026-07-24:
  # libcluster, then finch + nimble_pool; again 2026-07-26).
  #
  # This is the self-heal half of B-714. The other half — quiescing the builder
  # before a self-deploy swap so nothing is killed mid-write — belongs in the
  # control plane and is still owed; until it lands, this makes the damage
  # recoverable without an operator. A truncated artifact is never *repaired*,
  # only discarded: correctness comes from recompiling, never from trusting a
  # file whose write was interrupted.
  defp heal_truncated_build_cache(build) do
    lib_dir = Path.join(mix_build_path(build), "lib")

    case truncated_app_dirs(lib_dir) do
      [] ->
        {:ok, build}

      dirs ->
        names = dirs |> Enum.map(&Path.basename/1) |> Enum.sort()

        Logger.warning(
          "cache_heal: dropping #{length(dirs)} app dir(s) with 0-byte artifacts " <>
            "(B-714, likely a compile killed by a self-deploy swap): #{Enum.join(names, ", ")}"
        )

        progress(
          build,
          :building,
          "==> Cache heal: recompiling #{length(dirs)} app(s) with truncated artifacts — #{Enum.join(names, ", ")}"
        )

        Enum.each(dirs, &cache_rm_rf(build, &1))
        purged = purge_truncated_dep_artifacts(build)

        if purged != [] do
          Logger.warning(
            "cache_heal: removed #{length(purged)} 0-byte in-place dep artifact(s) so make " <>
              "actually rebuilds them: #{Enum.map_join(purged, ", ", &Path.basename/1)}"
          )
        end

        _ =
          push_telemetry(build, "build", "cache_heal", %{
            apps: names,
            count: length(dirs),
            purged_dep_artifacts: length(purged)
          })

        {:ok, build}
    end
  end

  # App dirs (`_build/<slug>/prod/lib/<app>`) containing at least one 0-byte
  # build artifact. A truncated `.app` is what Mix's dependency check trips
  # over; a truncated `.beam` fails later and just as fatally, so both count.
  #
  # `priv/**/*.so` counts too, and missing it took the whole control plane down
  # on 2026-08-21. A killed build left `picosat_nif.so` at 0 bytes; this scan
  # looked only at `ebin/*.{app,beam}`, saw a clean cache, and every ops_center
  # release for the next 90 minutes shipped a 0-byte NIF. Ash cannot boot
  # without picosat, so both replicas crash-looped with
  # `Failed to load NIF library: ... Exec format error` while their heartbeats
  # still reported healthy. A NIF is as load-bearing as a beam and truncates the
  # same way — the file extension is not what makes an artifact critical.
  @truncation_globs ["*/ebin/*.{app,beam}", "*/priv/*.so", "*/priv/**/*.so"]

  @doc false
  def truncated_app_dirs(lib_dir) do
    @truncation_globs
    |> Enum.flat_map(&(lib_dir |> Path.join(&1) |> Path.wildcard()))
    |> Enum.filter(&zero_byte?/1)
    |> Enum.map(&app_dir_of(&1, lib_dir))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  # …/lib/<app>/{ebin,priv}/…/<file> → …/lib/<app>. Taken from the path RELATIVE
  # to lib_dir rather than by counting `Path.dirname` hops, because a NIF can sit
  # at any depth under priv/ while a beam is always exactly two.
  defp app_dir_of(path, lib_dir) do
    case path |> Path.relative_to(lib_dir) |> Path.split() do
      [app | _] -> Path.join(lib_dir, app)
      _ -> nil
    end
  end

  # Dropping the `_build` copy is not enough for a NIF. elixir_make builds in
  # place under `deps/<app>/priv`, and make will not redo a 0-byte `.o` that is
  # still newer than its `.c` — so a recompile faithfully reproduces the
  # truncated output. That is exactly how one killed build poisoned every
  # subsequent release: the cache looked repaired and was not.
  #
  # Scoped to zero-byte files only; a healthy artifact is never touched.
  defp purge_truncated_dep_artifacts(build) do
    build.project_slug
    |> project_dir()
    |> Path.join("deps/*/priv/**/*.{so,o}")
    |> Path.wildcard()
    |> Enum.concat(
      build.project_slug
      |> project_dir()
      |> Path.join("deps/*/priv/*.{so,o}")
      |> Path.wildcard()
    )
    |> Enum.uniq()
    |> Enum.filter(&zero_byte?/1)
    |> case do
      [] ->
        []

      files ->
        files = Enum.filter(files, &in_build_tree?(build, &1))
        Enum.each(files, &File.rm/1)
        files
    end
  end

  @vendored_git_deps ~w(ops_center_runtime recollect)

  defp refresh_changed_git_deps(build, dir) do
    @vendored_git_deps
    |> Enum.filter(&project_uses_git_dep?(dir, &1))
    |> Enum.each(fn dep ->
      if git_dep_stale?(dir, dep) do
        progress(
          build,
          :building,
          "==> #{dep} git ref moved — refreshing (clone + recompile)..."
        )

        run_cmd(
          "rm",
          [
            "-rf",
            "deps/#{dep}",
            Path.join([mix_build_path(build), "lib", dep])
          ],
          dir,
          build,
          ignore_failure: true
        )
      else
        progress(build, :building, "==> #{dep} unchanged — keeping cached beams")
      end
    end)
  end

  # A vendored git dep is only relevant to projects that actually declare it.
  # Without this guard, a dep like `recollect` (only ops_center uses it) would
  # log a misleading "ref moved" and rm a nonexistent deps/ dir on every other
  # project's build, because git_dep_stale? fails safe to true when the lock has
  # no entry. Presence in mix.lock as a git dep is the signal.
  defp project_uses_git_dep?(dir, dep), do: not is_nil(locked_git_sha(dir, dep))

  # True when the dep's checked-out HEAD differs from the sha pinned in mix.lock,
  # or it isn't checked out yet. Fail-safe: any uncertainty (lock unreadable,
  # git error) returns true so we never ship a stale dep — the cost of a false
  # positive is one needless recompile, the cost of a false negative is the
  # B-123 stale-build-in-release wedge.
  defp git_dep_stale?(dir, dep) do
    case {locked_git_sha(dir, dep), checked_out_git_sha(dir, dep)} do
      {locked, checked_out} when is_binary(locked) and is_binary(checked_out) ->
        # mix.lock may store an abbreviated sha; compare on the shorter length.
        n = min(String.length(locked), String.length(checked_out))
        String.slice(locked, 0, n) != String.slice(checked_out, 0, n)

      _ ->
        true
    end
  end

  # Parse the locked git sha for `dep` straight out of mix.lock via regex (no
  # eval of repo-controlled content): `"<dep>": {:git, "<url>", "<sha>", ...`.
  # Public for unit testing.
  @doc false
  def locked_git_sha(dir, dep) do
    with {:ok, contents} <- File.read(Path.join(dir, "mix.lock")),
         [_, sha] <-
           Regex.run(
             ~r/"#{Regex.escape(dep)}":\s*\{:git,\s*"[^"]*",\s*"([0-9a-f]{7,40})"/,
             contents
           ) do
      sha
    else
      _ -> nil
    end
  end

  defp checked_out_git_sha(dir, dep) do
    dep_dir = Path.join([dir, "deps", dep])

    # Read the detached HEAD Mix leaves after checking out the locked sha.
    # Not `git rev-parse`: deps/ is written by the sandboxed build, and git
    # run by the agent there would honour planted config (core.fsmonitor…).
    # Anything but a plain sha → nil → treated as stale (refetch).
    with {:ok, head} <- File.read(Path.join([dep_dir, ".git", "HEAD"])),
         head = String.trim(head),
         true <- Regex.match?(~r/\A[0-9a-f]{40}\z/, head) do
      head
    else
      _ -> nil
    end
  end

  # B-137: prune deps that are no longer in mix.exs from BOTH `deps/` and the
  # persistent `_build` sidecar cache (MIX_BUILD_PATH). When a dep is removed
  # from mix.exs (e.g. bandit/plug/thousand_island in ca15b08) its compiled
  # beams linger in the cached `_build/<slug>/lib/<dep>` and can be packaged
  # into an internally-inconsistent release that boots `rc=0` without running
  # any Elixir — the 2026-06-09 self-build deadlock. `mix deps.clean --unused`
  # removes exactly the orphaned deps (resolved against mix.exs), so the
  # expensive compiled cache for CURRENT deps is preserved. ignore_failure: a
  # clean tree (nothing to prune) must never fail an otherwise-good build.
  defp prune_unused_deps(dir, build) do
    progress(build, :building, "==> Pruning deps removed from mix.exs (B-137)...")
    run_cmd("mix", ["deps.clean", "--unused"], dir, build, ignore_failure: true)
  end

  defp compile(build) do
    progress(build, :building, "==> Compiling...")
    dir = project_dir(build.project_slug)

    with :ok <- run_cmd("mix", compile_args(build), dir, build),
         :ok <- ensure_app_compiled(build) do
      record_built_sha(build)
      :ok
    end
  end

  # B-234 (proactive half): the persistent _build cache (B-128) can keep STALE
  # but PRESENT app beams across a source change — mix's mtime/manifest staleness
  # detection occasionally misses a file, so `mix compile` is a no-op and the
  # release ships old code from new source (the 2026-06-16 LF homepage 500). When
  # the build's git SHA differs from the SHA the cache was last compiled at,
  # compile with `--force` so every project source is recompiled regardless of
  # what staleness detection thinks. Deps are NOT forced (`--force` applies to the
  # current project only), so the expensive dep cache is preserved. First build
  # (no marker) or unchanged SHA pays nothing. `ensure_app_compiled/1` stays as
  # the reactive zero-beam backstop.
  #
  # B-716: this used to be a PROJECT-scoped `mix clean`, and that is now BANNED
  # here. `mix clean` is not "clear the app's beams" — it is
  # `File.rm_rf("<build_path>/../*/lib/<app>")`, i.e. it deletes the app's WHOLE
  # build dir. Rustler puts a from-source NIF's cargo target dir inside that dir
  # (`Application.app_dir(otp_app, "native/<crate>")`, and it hard-sets
  # CARGO_TARGET_DIR to it), so every build threw away the cargo cache and
  # rebuilt the crate's entire dep tree cold. Measured on a project with a large
  # NIF crate (~370 rlibs): an Elixir-ONLY build spent ~90% of ~30 min in cargo
  # starting from an empty target dir. A
  # forced compile gives the same freshness guarantee while leaving `native/`
  # alone, so cargo fingerprints hit and the crate is a no-op when its source
  # didn't change. If you ever need a harder reset, delete `ebin/`+`.mix/`
  # explicitly — never `mix clean`.
  @stale_sha_marker ".last_built_sha"

  defp compile_args(build) do
    sha = build.source_ref
    last = last_built_sha(build)

    if stale_app?(last, sha) do
      progress(
        build,
        :building,
        "==> source changed (#{short_sha(last)} → #{short_sha(sha)}); forcing a fresh app compile (B-234, cargo cache preserved per B-716)"
      )

      ["compile", "--force"]
    else
      ["compile"]
    end
  end

  # Pure decision: force only when we KNOW the cache was last built at a DIFFERENT
  # real SHA. Nil/blank current SHA (pull-mode) or no prior marker → don't force.
  @doc false
  @spec stale_app?(String.t() | nil, String.t() | nil) :: boolean()
  def stale_app?(last, current)
      when is_binary(last) and is_binary(current) and last != "" and current != "",
      do: last != current

  def stale_app?(_last, _current), do: false

  defp marker_path(build), do: Path.join(mix_build_path(build), @stale_sha_marker)

  defp last_built_sha(build) do
    case File.read(marker_path(build)) do
      {:ok, content} -> String.trim(content)
      {:error, _} -> nil
    end
  end

  # B-738. Base precedence: the project's last *ready* artifact (what actually
  # shipped) beats `.last_built_sha` (what this build cache last compiled —
  # per-cache, and reset by a cache wipe). Both are optional; with neither, the
  # range is recorded as unknown.
  #
  # Wrapped so a failure in attribution bookkeeping can never fail a build:
  # the range is metadata about the deploy, not part of producing it.
  # B-5263: metadata, like the commit range: never fails a build.
  defp read_anonymise_rules(build, source_ref) do
    case BuildAgent.AnonymiseRules.read(project_dir(build.project_slug), source_ref) do
      {:ok, text} ->
        text

      :none ->
        nil

      {:error, reason} ->
        Logger.warning("B-5263: .opscenter/anonymise.yml not reported: #{inspect(reason)}")
        nil
    end
  end

  defp resolve_commit_range(build, source_ref) do
    BuildAgent.CommitRange.resolve(project_dir(build.project_slug), source_ref,
      previous_ready_sha: BuildAgent.PgWriter.previous_ready_source_ref(build.project_slug),
      last_built_sha: last_built_sha(build)
    )
  rescue
    e ->
      Logger.warning("B-738: commit range unavailable (#{inspect(e)}) — recording unknown")
      BuildAgent.CommitRange.unknown()
  end

  defp record_built_sha(build) do
    sha = build.source_ref

    if is_binary(sha) and sha != "" do
      path = marker_path(build)

      case Sandbox.safe_write(project_cache_root(build), path, sha) do
        :ok -> :ok
        {:error, reason} -> Logger.warning("record_built_sha failed: #{inspect(reason)}")
      end
    end

    :ok
  end

  # Only reached after stale_app?/2 proved both shas are non-empty binaries.
  defp short_sha(sha) when is_binary(sha), do: String.slice(sha, 0, 12)

  # B-234: the persistent `_build` cache (B-128) can ship a STALE artifact from
  # CORRECT source. A project's cache was observed holding 0 app beams
  # (no router or live views) while deps were fully compiled, so
  # `mix release` assembled a release missing app modules — it looked like a
  # routing bug ([[B-233]]). We deliberately KEEP the incremental cache (a full
  # recompile of deps + app is the expensive part we want to avoid), so instead
  # of invalidating anything we just sanity-check the precise failure mode: after
  # an otherwise-successful `mix compile`, the project's own app ebin should
  # contain beams. If it's empty (the stale/incomplete-cache signature) force a
  # one-off app recompile — `mix compile --force` rebuilds the PROJECT only; the
  # deps cache stays. Normal builds keep the full cache and pay nothing here.
  defp ensure_app_compiled(build) do
    build_dir = mix_build_path(build)

    has_app_beams? =
      [build.project_slug, build.release_name]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.any?(fn app ->
        Path.wildcard(Path.join([build_dir, "lib", app, "ebin", "*.beam"])) != []
      end)

    if has_app_beams? do
      :ok
    else
      progress(
        build,
        :building,
        "==> App ebin empty after compile (B-234 stale cache) — forcing a clean app recompile..."
      )

      run_cmd("mix", ["compile", "--force"], project_dir(build.project_slug), build)
    end
  end

  defp build_assets(build) do
    dir = project_dir(build.project_slug)

    # Check if the project has an assets.deploy task by running it in dry-run style.
    # Bare-metal services like Fusebox don't have frontend assets.
    # `mix help` evaluates the project's mix.exs: sandboxed like any build step.
    if match?({_, 0}, exec_cmd("mix", ["help", "assets.deploy"], dir, build, [])) do
      # The build VM has asdf shims that intercept "node" and fail when
      # nodejs is not in the project's .tool-versions. Create wrapper scripts
      # that call the system node/npm and prepend them to PATH so mix asset
      # commands (tailwind, esbuild) resolve node correctly while still using
      # asdf for elixir/erlang.
      # In the agent-owned trusted dir: mounted read-only in the sandbox.
      node = write_trusted_file!(build, "node", "#!/bin/sh\nexec /usr/bin/node \"\$@\"\n")
      npm = write_trusted_file!(build, "npm", "#!/bin/sh\nexec /usr/bin/npm \"\$@\"\n")
      File.chmod!(node, 0o755)
      File.chmod!(npm, 0o755)
      wrapper_dir = Path.dirname(node)

      asset_path = "#{wrapper_dir}:#{asdf_path()}"

      progress(build, :building, "==> Installing JS dependencies...")

      run_cmd("npm", ["install"], Path.join(dir, "assets"), build,
        ignore_failure: true,
        env_override: %{"PATH" => asset_path}
      )

      progress(build, :building, "==> Setting up assets...")

      run_cmd("mix", ["assets.setup"], dir, build,
        ignore_failure: true,
        env_override: %{"PATH" => asset_path}
      )

      progress(build, :building, "==> Building assets...")
      run_cmd("mix", ["assets.deploy"], dir, build, env_override: %{"PATH" => asset_path})
    else
      progress(build, :building, "==> No assets task found, skipping assets build")
      :ok
    end
  end

  defp clean_symlinks(build) do
    dir = project_dir(build.project_slug)
    progress(build, :building, "==> Removing broken symlinks...")

    # Find and remove broken symlinks, excluding phoenix-colocated dirs
    # This mirrors the shell command from the existing build script
    script = """
    find . -type l -not -path './_build/*/phoenix-colocated/*' | while read lnk; do
      [ ! -e "$lnk" ] && rm -f "$lnk" && echo "    removed: $lnk"
    done
    true
    """

    run_shell(script, dir, build)
  end

  defp build_release(build) do
    # `mix release --overwrite` overwrites the app .beam/release files but does
    # NOT re-copy erts when the release's erts dir already exists (`copy_erts` is
    # existence-gated). Our release output lives under the PERSISTENT sidecar
    # MIX_BUILD_PATH (`/build/_build/<slug>/prod/rel`), so a once-truncated
    # `erts-*/bin/beam.smp` (e.g. from an ENOSPC build) stays 0-byte forever and
    # every later build ships an unbootable release that the B-137 guard then
    # rejects — wedged build_agent's own self-build 2026-06-17..22 (B-336). Purge
    # the rel output before assembling so erts is always freshly copied; the
    # expensive compiled `_build/lib` cache (the point of the sidecar) is untouched.
    _ = cache_rm_rf(build, Path.join(mix_build_path(build), "rel"))

    if build.project_type == :umbrella do
      build_umbrella_releases(build)
    else
      release_name = build.release_name || build.project_slug
      progress(build, :building, "==> Building release (#{release_name})...")

      run_cmd(
        "mix",
        ["release", release_name, "--overwrite"],
        project_dir(build.project_slug),
        build
      )
    end
  end

  # Build releases for umbrella projects based on deploy_plan.
  # Builds frontend and/or backend releases as needed.
  defp build_umbrella_releases(build) do
    plan = build.deploy_plan || %{frontend: :hot, backend: :skip}
    dir = project_dir(build.project_slug)

    # Frontend release (uses release_name from project config)
    frontend_result =
      if plan.frontend != :skip do
        release_name = build.release_name || "frontend"
        progress(build, :building, "==> Building frontend release (#{release_name})...")
        run_cmd("mix", ["release", release_name, "--overwrite"], dir, build)
      else
        progress(build, :building, "==> Skipping frontend release (no changes)")
        :ok
      end

    # Backend release (uses backend_release_name from project config)
    backend_result =
      if frontend_result == :ok && plan.backend != :skip do
        backend_name = build.backend_release_name || "backend"
        progress(build, :building, "==> Building backend release (#{backend_name})...")
        run_cmd("mix", ["release", backend_name, "--overwrite"], dir, build)
      else
        :ok
      end

    case {frontend_result, backend_result} do
      {:ok, :ok} -> :ok
      {{:error, _} = err, _} -> err
      {_, {:error, _} = err} -> err
    end
  end

  # B-137: release post-condition. The build_agent is the one project that
  # builds ITSELF, so a polluted sidecar cache (stale `_build`/deps/source) can
  # package an internally-inconsistent release whose boot manifest references
  # apps that no longer match the dep tree — it then boots `rc=0` WITHOUT
  # running any Elixir (the 2026-06-09 deadlock: bandit/plug/thousand_island/
  # websock were bundled after being removed from mix.exs in ca15b08, and ops_center
  # — a separate OTP app in the same release — still heartbeat `:ok`, so the
  # B-126 gate declared a wedged build "converged").
  #
  # Two post-conditions, in order of how the wedge actually bites:
  #
  # 1. INTEGRITY (the real 2026-06-09 cause). `mix release` writes the release
  #    to MIX_BUILD_PATH on the sidecar cache, which caches `_build` for the
  #    WHOLE fleet and runs chronically near-full. When it momentarily hits
  #    ENOSPC mid-release, every file gets an inode but no data blocks → a
  #    0-byte `erts-*/bin/beam.smp` (the 56 MB emulator), 0-byte `.beam`s, a
  #    0-byte COOKIE. The release "builds" (no hard error) but `bin/<rel> start`
  #    invokes an empty emulator → exits rc=0 WITHOUT running any Elixir. ops_center
  #    (a separate OTP app, started over HTTP) still heartbeats `:ok` → the
  #    B-126 gate declares the wedged build "converged". Assert the critical
  #    binaries/beams are non-zero; a truncated release fails the build loudly
  #    rather than shipping an unbootable artifact that deadlocks the builder.
  #
  # 2. APP-LIST. Assert every application bundled (a `lib/<app>-<vsn>` dir) is
  #    accounted for by the resolved dep tree (stdlib ∪ mix.lock ∪ project
  #    apps); an unjustified app means a removed/stale dep leaked in from a
  #    polluted cache.
  #
  # Integrity is deterministic (file stats) and fatal on any finding. The
  # app-list check is fail-SAFE: if the app sets can't be determined, it warns
  # and passes — only a POSITIVE detection of an unjustified app is fatal.
  defp verify_release(build) do
    case release_roots(build) do
      [] ->
        Logger.warning("verify_release: skipped (no release dirs under #{release_base(build)})")
        progress(build, :building, "==> Release verify skipped: no release dirs")
        :ok

      roots ->
        # B-144: surgically prune app dirs the release kept after they left the
        # dep tree (mix release overwrites files but never deletes removed apps —
        # a Cowboy→Bandit switch left cowboy/ranch/… in rel/<name>/lib and wedged
        # every build of that project on the app-list guard). Runs BEFORE the
        # integrity + app-list checks so a dropped dependency self-heals instead of
        # failing the build. Removes ONLY apps absent from the resolved dep tree;
        # the dep tree is never touched.
        _ = prune_unexpected_release_apps(build)

        case Enum.flat_map(roots, &release_integrity_findings/1) do
          [] ->
            verify_release_apps(build)

          findings ->
            msg =
              "release integrity check failed (B-137): #{Enum.join(findings, "; ")} — " <>
                "0-byte release files mean a truncated/ENOSPC build. Refusing to register " <>
                "an unbootable artifact."

            progress(build, :building, "==> RELEASE VERIFY FAILED: #{msg}")
            Logger.error("verify_release: #{msg}")
            {:error, msg}
        end
    end
  end

  # Release output dir(s) under MIX_BUILD_PATH/rel — one for a standard
  # project, frontend+backend for umbrella.
  defp release_roots(build) do
    release_base(build)
    |> Path.join("*")
    |> Path.wildcard()
    |> Enum.filter(&File.dir?/1)
  end

  @doc false
  # B-137 integrity: the files that MUST carry bytes for the release to boot.
  # The 56 MB `beam.smp` emulator and the project's compiled `.beam`s; a single
  # 0-byte one means the build was truncated (ENOSPC on the sidecar) and the
  # artifact is unbootable. Returns a list of human-readable findings ([] = ok).
  # Public for unit testing.
  def release_integrity_findings(rel_root) do
    emulator_findings =
      case Path.wildcard(Path.join(rel_root, "erts-*/bin/beam.smp")) do
        [] ->
          ["erts emulator missing (no erts-*/bin/beam.smp)"]

        paths ->
          for p <- paths,
              zero_byte?(p),
              do: "0-byte erts emulator: #{Path.relative_to(p, rel_root)}"
      end

    zero_beams =
      Path.wildcard(Path.join(rel_root, "lib/*/ebin/*.beam"))
      |> Enum.filter(&zero_byte?/1)

    beam_findings =
      case zero_beams do
        [] ->
          []

        list ->
          [
            "#{length(list)} compiled .beam file(s) are 0 bytes (e.g. #{Path.relative_to(hd(list), rel_root)})"
          ]
      end

    emulator_findings ++ beam_findings
  end

  defp zero_byte?(path) do
    match?({:ok, %{size: 0}}, File.stat(path))
  end

  # B-144: self-heal a release that bundles apps removed from the dep tree.
  # `mix release` overwrites files but never deletes the app dirs of deps that
  # were dropped from mix.exs, so removing a dependency leaves stale apps in
  # `rel/<name>/lib` that the app-list guard below would reject forever (until a
  # manual cache clear). Surgically delete ONLY those stale dirs — apps present
  # in the release but absent from stdlib ∪ mix.lock ∪ project apps — and never
  # touch anything in the dep tree. The current release's boot script is
  # regenerated from the live deps, so it never references the pruned apps;
  # they are unreferenced dead weight. Fail-safe: if the allowed set can't be
  # computed, prune nothing (the guard below skips on the same condition).
  defp prune_unexpected_release_apps(build) do
    with {:ok, release_apps} <- release_bundled_apps(build),
         {:ok, allowed} <- allowed_apps(build) do
      case unexpected_release_apps(release_apps, allowed) do
        [] ->
          :ok

        unexpected ->
          removed = prune_release_app_dirs(release_base(build), unexpected)

          Enum.each(removed, &Logger.warning("verify_release: removed stale release dir #{&1}"))

          msg =
            "pruned #{length(removed)} stale app dir(s) the release kept after they " <>
              "left the dep tree (B-144): #{Enum.join(unexpected, ", ")}"

          progress(build, :building, "==> #{msg}")
          Logger.warning("verify_release: #{msg}")
          :ok
      end
    else
      {:error, reason} ->
        Logger.warning("verify_release: prune skipped (#{inspect(reason)})")
        :ok
    end
  end

  @doc false
  # B-144: delete the `<rel>/<name>/lib/<app>-<vsn>` dirs for the given app names
  # (the stale set from `unexpected_release_apps/2`). Only dirs whose app name is
  # in `unexpected` are removed; everything else (the whole dep tree) is left
  # intact. Returns the removed dir paths. Public for unit testing.
  def prune_release_app_dirs(rel_base, unexpected) do
    unexpected_set = MapSet.new(unexpected)

    Path.wildcard(Path.join([rel_base, "*", "lib", "*"]))
    |> Enum.filter(&File.dir?/1)
    |> Enum.filter(&Sandbox.contained?(rel_base, &1))
    |> Enum.filter(fn dir ->
      MapSet.member?(unexpected_set, app_name_from_lib_dir(Path.basename(dir)))
    end)
    |> Enum.map(fn dir ->
      _ = File.rm_rf(dir)
      dir
    end)
  end

  # App-list post-condition (skippable): no app bundled that isn't justified by
  # the resolved dep tree. After the B-144 prune above this should always pass;
  # it remains as the backstop (and still fails hard if prune could not run).
  defp verify_release_apps(build) do
    with {:ok, release_apps} <- release_bundled_apps(build),
         {:ok, allowed} <- allowed_apps(build) do
      case unexpected_release_apps(release_apps, allowed) do
        [] ->
          progress(
            build,
            :building,
            "==> Release verified: #{length(release_apps)} apps present (non-zero), all in the resolved dep tree"
          )

          :ok

        unexpected ->
          msg =
            "release still bundles #{length(unexpected)} app(s) not in the resolved dep tree " <>
              "after the B-144 prune (rm failed or the set changed mid-build): " <>
              "#{Enum.join(unexpected, ", ")} — polluted build cache (B-137). " <>
              "Refusing to register an internally-inconsistent release."

          progress(build, :building, "==> RELEASE VERIFY FAILED: #{msg}")
          Logger.error("verify_release: #{msg}")
          {:error, msg}
      end
    else
      # B-729: a stdlib allow-list we could not build is NOT a passing check.
      # This branch used to swallow it and return :ok, so a drifted/missing
      # toolchain path silently DISABLED the B-137 guard — the one thing standing
      # between a polluted build cache and an unbootable release getting
      # registered. Fail closed (R10: no half-success); the message names the
      # dirs so the fix is obvious.
      {:error, {:stdlib_enumeration_failed, dirs}} ->
        msg =
          "release app-list check could not run: no OTP/Elixir applications found under " <>
            "#{Enum.join(dirs, ", ")} — the toolchain the build targeted is not installed there, " <>
            "so the B-137 allow-list would be missing kernel/stdlib/crypto/… Refusing to register " <>
            "an unverified release (B-729)."

        progress(build, :building, "==> RELEASE VERIFY FAILED: #{msg}")
        Logger.error("verify_release: #{msg}")
        {:error, msg}

      {:error, reason} ->
        # Any OTHER reason (e.g. the release dir could not be enumerated) keeps
        # the previous behaviour — do not block an otherwise-good build on it.
        Logger.warning("verify_release: app-list check skipped (#{inspect(reason)})")

        progress(
          build,
          :building,
          "==> Release app-list check skipped: #{inspect(reason)}"
        )

        :ok
    end
  end

  @doc false
  # B-137: pure core of the post-condition — apps bundled in the release that
  # have no justification in the allowed set (stdlib ∪ deps ∪ project apps).
  # Public for unit testing.
  def unexpected_release_apps(release_apps, allowed) do
    Enum.uniq(release_apps) -- Enum.uniq(allowed)
  end

  # Apps whose beams are actually present in the built release(s): the
  # basenames of `<rel_base>/<rel_name>/lib/<app>-<vsn>` dirs. Globs across all
  # release dirs so umbrella (frontend+backend) is covered too.
  defp release_bundled_apps(build) do
    rel_base = release_base(build)

    case Path.wildcard(Path.join([rel_base, "*", "lib", "*"])) do
      [] ->
        {:error, :no_release_lib_dirs}

      paths ->
        apps =
          paths
          |> Enum.filter(&File.dir?/1)
          |> Enum.map(&app_name_from_lib_dir(Path.basename(&1)))
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        {:ok, apps}
    end
  end

  # A release lib dir is `<app>-<vsn>`; app names are snake_case atoms (no `-`)
  # and versions start with a digit, so the segment before the first `-` is the
  # app name. Defensive: a dir with no `-` is taken as-is.
  @doc false
  def app_name_from_lib_dir(basename) do
    case String.split(basename, "-", parts: 2) do
      [app, _vsn] -> app
      [app] -> app
    end
  end

  # The allowed universe: stdlib (OTP+Elixir) ∪ mix.lock deps ∪ project apps.
  # Returns {:error, _} if stdlib enumeration fails so verify_release skips
  # rather than false-failing a good build on an empty allow-list.
  defp allowed_apps(build) do
    case stdlib_apps(build) do
      [] -> {:error, {:stdlib_enumeration_failed, stdlib_lib_dirs(build)}}
      stdlib -> {:ok, Enum.uniq(stdlib ++ lock_apps(build) ++ project_apps(build))}
    end
  end

  # OTP + Elixir application names from the asdf toolchain the build targets.
  # These are legitimately in any release but never appear in mix.lock.
  defp stdlib_apps(build) do
    build
    |> stdlib_lib_dirs()
    |> Enum.flat_map(&app_names_in_lib_dir/1)
    |> Enum.uniq()
  end

  # B-729: the lib dirs come from the project's OWN `.tool-versions` — the file
  # the `toolchain` step feeds to `asdf install`, so by construction it names the
  # toolchain `mix release` actually bundles.
  #
  # These used to be module attributes built from a hardcoded
  # `@asdf_erlang_version "28.3.2"` while every project's `.tool-versions` said
  # `erlang 28.5`. It only ever worked because the build VM's persistent cache
  # happened to still hold a 28.3.2 install alongside 28.5, and OTP app *names*
  # barely differ between them — correct by accident, resting on leftover state
  # in something that is explicitly a cache (manifest §1.3). Prune that install,
  # rebuild the VM, or let asdf keep only what `.tool-versions` asks for, and the
  # path stops resolving: the allow-list silently loses `kernel`/`stdlib`/`crypto`/…
  # and either false-fails every build or (both dirs gone) disables the B-137
  # guard entirely. B-336 listed deriving this as acceptance and never delivered it.
  defp stdlib_lib_dirs(build) do
    versions = tool_versions(build)

    [
      Path.join([@asdf_installs_dir, "erlang", versions.erlang, "lib"]),
      Path.join([@asdf_installs_dir, "elixir", versions.elixir, "lib"])
    ]
  end

  # Parse `<tool> <version>` lines out of the project's `.tool-versions`. Falls
  # back to the pipeline's bootstrap versions only when the file is unreadable or
  # lacks the line — a project without a pin builds against whatever the toolchain
  # step installed, which is those same defaults.
  defp tool_versions(build) do
    build.project_slug
    |> project_dir()
    |> Path.join(".tool-versions")
    |> tool_versions_from_file()
  end

  @doc false
  def tool_versions_from_file(path) do
    parsed =
      case File.read(path) do
        {:ok, content} -> Toolchain.parse(content)
        {:error, _} -> %{}
      end

    %{
      erlang: Map.get(parsed, "erlang", @asdf_erlang_version),
      elixir: Map.get(parsed, "elixir", @asdf_elixir_version)
    }
  end

  defp app_names_in_lib_dir(lib_dir) do
    case File.ls(lib_dir) do
      {:ok, entries} -> Enum.map(entries, &app_name_from_lib_dir/1)
      {:error, _} -> []
    end
  end

  # Dependency app names from the project's mix.lock — the resolved dep tree
  # (direct + transitive). After the B-137 hard-reset to the exact SHA, this is
  # authoritative for the version being built.
  defp lock_apps(build) do
    case BuildAgent.MixLock.read(project_dir(build.project_slug)) do
      {:ok, lock_map} ->
        Enum.map(lock_map, fn {name, _} -> to_string(name) end)

      {:error, :enoent} ->
        []

      {:error, reason} ->
        Logger.warning("verify_release: mix.lock refused: #{inspect(reason)}")
        []
    end
  end

  # The project's own OTP app name(s) — never in mix.lock. Read from mix.exs
  # `app:` (the slug can differ from the OTP app, e.g. site → :my_site), plus
  # umbrella sub-apps under apps/.
  defp project_apps(build) do
    dir = project_dir(build.project_slug)

    umbrella_dirs =
      case File.ls(Path.join(dir, "apps")) do
        {:ok, entries} -> Enum.filter(entries, &File.dir?(Path.join([dir, "apps", &1])))
        _ -> []
      end

    umbrella_apps =
      Enum.map(umbrella_dirs, fn a ->
        app_from_mix_exs(Path.join([dir, "apps", a, "mix.exs"])) || a
      end)

    ([app_from_mix_exs(Path.join(dir, "mix.exs"))] ++ umbrella_apps ++ umbrella_dirs)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
  end

  defp app_from_mix_exs(path) do
    case File.read(path) do
      {:ok, content} ->
        case Regex.run(~r/app:\s*:([a-z][a-z0-9_]*)/, content) do
          [_, name] -> name
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp create_tarball(build) do
    if build.project_type == :umbrella do
      create_umbrella_tarballs(build)
    else
      create_single_tarball(build)
    end
  end

  defp create_umbrella_tarballs(build) do
    plan = build.deploy_plan || %{frontend: :hot, backend: :skip}

    # Create frontend tarball
    frontend_result =
      if plan.frontend != :skip do
        release_name = build.release_name || "frontend"
        progress(build, :building, "==> Creating frontend tarball (#{release_name})...")
        do_create_tarball(build, release_name)
      else
        :ok
      end

    # Create backend tarball
    backend_result =
      if frontend_result == :ok && plan.backend != :skip do
        backend_name = build.backend_release_name || "backend"
        progress(build, :building, "==> Creating backend tarball (#{backend_name})...")
        do_create_tarball(build, backend_name)
      else
        :ok
      end

    case {frontend_result, backend_result} do
      {:ok, :ok} -> :ok
      {{:error, _} = err, _} -> err
      {_, {:error, _} = err} -> err
    end
  end

  defp bake_images(build) do
    if build.project_type == :umbrella do
      progress(build, :building, "==> Baking workspace images...")

      case BuildAgent.ImageBaker.bake_images(build) do
        :ok ->
          progress(build, :building, "    Image bake complete (or skipped)")
          :ok

        {:ok, image_path} ->
          progress(build, :building, "    Image baked: #{image_path}")
          :ok

        {:error, reason} ->
          # Image bake failure is not fatal — the frontend can still deploy
          progress(build, :building, "    Image bake failed (non-fatal): #{reason}")
          :ok
      end
    else
      :ok
    end
  end

  defp create_single_tarball(build) do
    dir = project_dir(build.project_slug)
    rel_base = release_base(build)

    progress(build, :building, "==> Creating release tarball...")

    # Auto-detect release directory name
    case File.ls(rel_base) do
      {:ok, entries} ->
        rel_dir =
          entries
          |> Enum.filter(fn entry -> File.dir?(Path.join(rel_base, entry)) end)
          |> List.first()

        if rel_dir do
          File.mkdir_p!(@releases_dir)
          tarball = "#{@releases_dir}/#{build.project_slug}_#{build.version}.tar.gz"

          progress(build, :building, "    Release dir: #{rel_dir}")

          # B-136: bundle the project's packages manifest INTO the release tarball
          # (as `<rel_dir>/.fusebox-packages`) so the declared apk/DOWNLOAD set
          # travels content-addressed with the artifact to EVERY server. Per-server
          # assembly reads it from /opt/app/.fusebox-packages and installs/verifies
          # the packages — closing the gap where a peer server assembled a
          # packageless image from a base missing the project's apk packages.
          packages_src = Path.join(dir, "packages")

          # The release dir is sandbox-written: copy inside the sandbox, so a
          # planted symlink cannot redirect an agent write.
          with true <- Sandbox.regular_file?(packages_src),
               :ok <-
                 run_cmd(
                   "cp",
                   ["--", "packages", Path.join([rel_base, rel_dir, ".fusebox-packages"])],
                   dir,
                   build
                 ) do
            progress(build, :building, "    Bundled packages manifest into tarball")
          end

          case sandboxed_tarball(build, tarball, ["-C", rel_base, "#{rel_dir}/"], dir) do
            :ok ->
              progress(build, :building, "    Tarball: #{tarball}")
              Logger.info("Release tarball created: #{tarball}")

              # Copy packages file to releases dir if present in project root.
              # The packages file lists Alpine (apk) package names for runtime deps.
              # image-inject installs these into the VM image via chroot.
              packages_src = Path.join(dir, "packages")

              # Regular file only: a symlinked `packages` must not copy an
              # agent file into the releases dir.
              if Sandbox.regular_file?(packages_src) do
                packages_dest =
                  "#{@releases_dir}/#{build.project_slug}_#{build.version}.packages"

                File.cp!(packages_src, packages_dest)
                progress(build, :building, "    Packages file: #{packages_dest}")
              end

              :ok

            error ->
              error
          end
        else
          {:error, "No release directory found in _build/prod/rel/"}
        end

      {:error, reason} ->
        {:error, "Cannot read release dir #{rel_base}: #{inspect(reason)}"}
    end
  end

  # Create a tarball for a specific named release (used by umbrella projects)
  defp do_create_tarball(build, release_name) do
    dir = project_dir(build.project_slug)
    rel_base = release_base(build)
    rel_path = Path.join(rel_base, release_name)

    if File.dir?(rel_path) do
      File.mkdir_p!(@releases_dir)
      tarball = "#{@releases_dir}/#{build.project_slug}_#{release_name}_#{build.version}.tar.gz"

      case sandboxed_tarball(build, tarball, ["-C", rel_base, "#{release_name}/"], dir) do
        :ok ->
          progress(build, :building, "    Tarball: #{tarball}")
          :ok

        error ->
          error
      end
    else
      {:error, "Release directory not found: #{rel_path}"}
    end
  end

  defp create_beam_tarball(build) do
    dir = project_dir(build.project_slug)
    rel_base = release_base(build)

    progress(build, :building, "==> Creating beam tarball for hot upgrades...")

    case File.ls(rel_base) do
      {:ok, entries} ->
        rel_dir =
          entries
          |> Enum.filter(fn entry -> File.dir?(Path.join(rel_base, entry)) end)
          |> List.first()

        if rel_dir do
          rel_root = Path.join(rel_base, rel_dir)
          beam_tarball = "#{@releases_dir}/#{build.project_slug}_#{build.version}_beams.tar.gz"

          # Only include the project's own beams (not deps).
          # Deps never change during a hot upgrade (mix.lock changes force cold deploy).
          # This keeps the tarball small (~500KB instead of 30MB).
          #
          # The OTP app name (used in lib/ dirs) may differ from the release name.
          # E.g., release "site" has OTP app "my_site" → lib/my_site-*/ebin/*.beam
          # We match the project slug (which IS the OTP app name) and also the slug_web variant.
          slug = build.project_slug

          # Match the project's own app lib dir (e.g., lib/my_site-0.1.xxx/ebin/*.beam)
          beam_files =
            Path.wildcard(Path.join(rel_root, "lib/#{slug}-*/ebin/*.beam"))
            |> Enum.map(&Path.relative_to(&1, rel_root))

          # Also include the _web app if it exists as a separate lib dir
          web_beam_files =
            Path.wildcard(Path.join(rel_root, "lib/#{slug}_web-*/ebin/*.beam"))
            |> Enum.map(&Path.relative_to(&1, rel_root))

          # Include static assets for CSS/JS changes
          static_files =
            Path.wildcard(Path.join(rel_root, "lib/#{slug}-*/priv/static/**/*"))
            |> Enum.reject(&File.dir?/1)
            |> Enum.map(&Path.relative_to(&1, rel_root))

          all_files = beam_files ++ web_beam_files ++ static_files

          if all_files != [] do
            # Write file list to a temp file for tar --files-from
            list_file =
              write_trusted_file!(build, "beam_files_list", Enum.join(all_files, "\n"))

            case sandboxed_tarball(
                   build,
                   beam_tarball,
                   ["-C", rel_root, "--files-from", list_file],
                   dir
                 ) do
              :ok ->
                File.rm(list_file)

                progress(
                  build,
                  :building,
                  "    Beam tarball: #{beam_tarball} (#{length(beam_files)} beams, #{length(static_files)} static)"
                )

                :ok

              error ->
                File.rm(list_file)
                error
            end
          else
            progress(build, :building, "    No beam files found, skipping beam tarball")
            :ok
          end
        else
          # Not fatal — hot upgrade just won't be available
          progress(
            build,
            :building,
            "    No release directory found, skipping beam tarball"
          )

          :ok
        end

      {:error, _reason} ->
        # Release dir was cleaned up by create_tarball step; this is expected
        # if cleanup_old_releases ran first (but we now run beam_tarball before cleanup)
        progress(build, :building, "    Release dir not found, skipping beam tarball")
        :ok
    end
  end

  @releases_keep 2

  defp cleanup_old_releases(build) do
    slug = build.project_slug

    # Clean old release tarballs — keep only the latest @releases_keep per project
    # Exclude beam tarballs (*_beams.tar.gz) from the main cleanup — they follow their own lifecycle
    tarballs =
      Path.wildcard("#{@releases_dir}/#{slug}_*.tar.gz")
      |> Enum.reject(&String.ends_with?(&1, "_beams.tar.gz"))
      |> Enum.sort_by(&File.stat!(&1).mtime, :desc)

    # Also clean old beam tarballs with the same retention policy
    beam_tarballs =
      Path.wildcard("#{@releases_dir}/#{slug}_*_beams.tar.gz")
      |> Enum.sort_by(&File.stat!(&1).mtime, :desc)

    if length(beam_tarballs) > @releases_keep do
      Enum.drop(beam_tarballs, @releases_keep)
      |> Enum.each(fn f ->
        File.rm(f)
        progress(build, :building, "    Cleaned old beam tarball: #{Path.basename(f)}")
      end)
    end

    packages =
      Path.wildcard("#{@releases_dir}/#{slug}_*.packages")
      |> Enum.sort(:desc)

    removed =
      Enum.drop(tarballs, @releases_keep) ++ Enum.drop(packages, @releases_keep)

    Enum.each(removed, &File.rm/1)

    if removed != [] do
      Logger.info("Cleaned #{length(removed)} old release files for #{slug}")
      progress(build, :building, "    Cleaned #{length(removed)} old release files")
    end

    # Clean Mix release staging dir to free space (the tarball has what we need).
    # MUST use MIX_BUILD_PATH (/build/_build/<slug>/prod) — the real build path on
    # sidecar — NOT <project>/_build/prod, which does not exist (the build sets
    # MIX_BUILD_PATH directly, so `rel/` and the internal tarballs land flat under
    # /build/_build/<slug>/prod). The old path was a silent no-op, so the staging dir
    # and per-build release tarballs accumulated on the sidecar indefinitely
    # (observed: 13 × ~105 MB stranded for one project, causing disk pressure).
    rel_staging = Path.join(mix_build_path(build), "rel")

    case cache_rm_rf(build, rel_staging) do
      {:ok, _} ->
        Logger.info("Cleaned release staging dir: #{rel_staging}")

      _ ->
        :ok
    end

    # Clean internal mix release tarballs that accumulate under MIX_BUILD_PATH.
    # `mix release` generates a tarball per build (e.g. my_app-0.1.*.tar.gz)
    # and these never get cleaned up, eventually filling the build VM sidecar.
    build_prod_dir = mix_build_path(build)

    internal_tarballs =
      Path.wildcard("#{build_prod_dir}/*.tar.gz")
      |> Enum.sort(:desc)

    old_internal = Enum.drop(internal_tarballs, 1)

    Enum.each(old_internal, &File.rm/1)

    if old_internal != [] do
      Logger.info("Cleaned #{length(old_internal)} internal release tarballs for #{slug}")
      progress(build, :building, "    Cleaned #{length(old_internal)} old build artifacts")
    end

    :ok
  end

  # --- Command Execution ---

  # Runs a command for the build. Repository-controlled code may run as part
  # of almost any build command (mix evaluates mix.exs; npm/composer run
  # scripts), so commands run in the build sandbox (BuildAgent.Sandbox)
  # unless the call site passes `trusted: true` — only for commands that do
  # not execute repository code (git with the agent's keys, toolchain
  # installers, apk).
  defp run_cmd(cmd, args, cd, build, opts \\ []) do
    ignore_failure = Keyword.get(opts, :ignore_failure, false)

    Logger.info("Running: #{cmd} #{Enum.join(args, " ")} in #{cd}")

    case exec_cmd(cmd, args, cd, build, opts) do
      {:error, msg} ->
        # The executable couldn't be spawned (or the sandbox refused). A clean
        # {:error, …} marks the build failed instead of crashing the Task and
        # leaving the queue row to be reaped at 900s (2026-06-03 incident).
        Logger.error("run_cmd: #{msg}")
        if ignore_failure, do: :ok, else: {:error, msg}

      {output, 0} ->
        stream_output(build, output)
        :ok

      {output, exit_code} ->
        stream_output(build, output)

        if ignore_failure do
          Logger.info("Command failed (ignored): #{cmd} exit=#{exit_code}")
          :ok
        else
          Logger.error("Command failed: #{cmd} #{Enum.join(args, " ")} exit=#{exit_code}")

          {:error,
           "#{cmd} #{List.first(args)} failed (exit #{exit_code}): #{String.slice(output, -500, 500)}"}
        end
    end
  end

  defp run_shell(script, cd, build) do
    case exec_cmd("sh", ["-c", script], cd, build, []) do
      {:error, msg} ->
        {:error, msg}

      {output, _exit_code} ->
        stream_output(build, output)
        :ok
    end
  end

  # Trusted git: the agent's deploy keys, never inside the sandbox. The
  # checkout's worktree belongs to the sandbox uid while `.git` stays root's
  # (Sandbox.prepare/1) and is read-only inside the sandbox, so the sandbox
  # cannot plant config or hooks this would execute; `safe.directory` only
  # silences git's ownership check for that split.
  defp git_cmd(args, cd, build, opts \\ []) do
    run_cmd("git", ["-c", "safe.directory=*" | args], cd, build, [trusted: true] ++ opts)
  end

  # `{output, exit_status}` or `{:error, msg}`.
  defp exec_cmd(cmd, args, cd, build, opts) do
    env = merge_env(build_env(build), Keyword.get(opts, :env_override, %{}))

    if Keyword.get(opts, :trusted, false) do
      system_cmd(resolve_executable(cmd, env), args, cd, env)
    else
      case Sandbox.check() do
        :ok ->
          spec = sandbox_spec(build, cd, env)

          with :ok <- ensure_sandbox_prepared(build, spec) do
            Sandbox.run(spec, resolve_executable(cmd, env), args)
          end

        :off ->
          warn_sandbox_off(build)
          system_cmd(resolve_executable(cmd, env), args, cd, env)

        {:error, _} = error ->
          progress(build, :building, "    #{elem(error, 1)}")
          error
      end
    end
  end

  defp system_cmd(exe, args, cd, env) do
    System.cmd(exe, args, cd: cd, env: env, stderr_to_stdout: true)
  rescue
    e in ErlangError ->
      {:error, "#{exe} could not be executed: #{Exception.message(e)}"}
  end

  # Override values are plain strings; an override replaces the base entry.
  defp merge_env(env, overrides) do
    overrides
    |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)
    |> Enum.reduce(env, fn {k, v}, acc ->
      Enum.reject(acc, fn {ek, _} -> ek == k end) ++ [{k, v}]
    end)
  end

  defp warn_sandbox_off(build) do
    key = {:build_sandbox_off_warned, build.id}

    unless Process.get(key) do
      Process.put(key, true)

      msg =
        "WARNING: BUILD_SANDBOX=off — repository code runs with the build agent's " <>
          "privileges (root, agent credentials, shared toolchains). Only build trusted repositories."

      Logger.warning(msg, project: build.project_slug)
      progress(build, :building, "    #{msg}")
    end
  end

  # --- Build sandbox layout ---
  #
  # /build/_sandbox/home/<slug>     per-project HOME and package caches (rw)
  # /build/_sandbox/out/<slug>      per-project output dir; tarballs land here (rw)
  # /build/_sandbox/trusted/<slug>  files the agent writes for the sandbox (ro)
  # /build/_gitmirror               bare mirrors of git deps, fetched by the agent (ro)

  @sandbox_root "#{@build_root}/_sandbox"
  @git_mirror_root "#{@build_root}/_gitmirror"

  @doc false
  def sandbox_home(build), do: Path.join([@sandbox_root, "home", build.project_slug])
  @doc false
  def sandbox_out_dir(build), do: Path.join([@sandbox_root, "out", build.project_slug])
  @doc false
  def sandbox_trusted_dir(build), do: Path.join([@sandbox_root, "trusted", build.project_slug])

  @doc """
  The sandbox for one command of `build`: writable checkout (with `.git`
  read-only), the project's own `_build` cache, sandbox home and output dir,
  and the profile staging dir when it exists; toolchains read-only.
  """
  def sandbox_spec(build, cd, env) do
    {uid, gid} = Sandbox.ids()
    dir = project_dir(build.project_slug)
    staging = Path.dirname(Common.staging_app_dir(build))

    rw =
      [dir, project_cache_root(build), sandbox_home(build), sandbox_out_dir(build)] ++
        if(File.dir?(staging), do: [staging], else: [])

    %Sandbox{
      rw: rw,
      ro: [
        @asdf_dir,
        @mix_home_base,
        @cargo_home,
        @rustup_home,
        "/root/.cargo",
        Path.join(@build_root, "tools"),
        @git_mirror_root,
        sandbox_trusted_dir(build)
      ],
      ro_over: [Path.join(dir, ".git")],
      ro_files: sandbox_gitconfig_bind(),
      home: sandbox_home(build),
      cd: cd,
      # asdf's data dir defaults to $HOME/.asdf, and the sandbox has its own
      # HOME: without this every shim answers "unknown command: mix".
      env:
        env ++ [{"ASDF_DATA_DIR", @asdf_dir}] ++ Sandbox.git_mirror_env(existing_git_mirrors(dir)),
      uid: uid,
      gid: gid,
      privileged?: sandbox_privileged?(),
      bwrap: System.find_executable("bwrap") || "bwrap",
      setpriv: System.find_executable("setpriv") || "setpriv"
    }
  end

  @sandbox_gitconfig "[safe]\n\tdirectory = *\n"

  # git strips GIT_CONFIG_* from the environment when it starts upload-pack for a
  # local repository, so the safe.directory in git_mirror_env/1 never reaches it
  # and the root-owned mirrors fail with "detected dubious ownership". Bound at
  # /etc/gitconfig, git reads this as system config, which it keeps.
  defp sandbox_gitconfig_bind do
    case ensure_sandbox_gitconfig(@sandbox_root) do
      {:ok, path} -> [{path, "/etc/gitconfig"}]
      {:error, _} -> []
    end
  end

  @doc false
  @spec ensure_sandbox_gitconfig(Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def ensure_sandbox_gitconfig(dir) do
    path = Path.join(dir, "gitconfig")

    with false <- File.read(path) == {:ok, @sandbox_gitconfig},
         :ok <- File.mkdir_p(dir),
         :ok <- File.write(path, @sandbox_gitconfig),
         :ok <- File.chmod(path, 0o644) do
      {:ok, path}
    else
      true -> {:ok, path}
      {:error, _} = error -> error
    end
  end

  defp sandbox_privileged? do
    case Process.get(:build_sandbox_privileged) do
      nil ->
        value = Sandbox.privileged?()
        Process.put(:build_sandbox_privileged, value)
        value

      value ->
        value
    end
  end

  # chown is recursive over the caches, so it runs once per build and
  # writable-dir set (the staging dir appears mid-build for profile builds).
  defp ensure_sandbox_prepared(build, spec) do
    key = {:build_sandbox_prepared, build.id, spec.rw}

    if Process.get(key) do
      :ok
    else
      with :ok <- Sandbox.prepare(spec) do
        Process.put(key, true)
        :ok
      end
    end
  end

  # Git dependencies (literal mix.lock parse) whose URL the agent may fetch.
  defp git_dep_urls(dir) do
    case File.read(Path.join(dir, "mix.lock")) do
      {:ok, contents} ->
        ~r/\{:git,\s*"([^"]+)"/
        |> Regex.scan(contents, capture: :all_but_first)
        |> List.flatten()
        |> Enum.uniq()
        |> Enum.filter(&Sandbox.valid_git_url?/1)

      _ ->
        []
    end
  end

  defp existing_git_mirrors(dir) do
    for url <- git_dep_urls(dir),
        path = Sandbox.mirror_path(@git_mirror_root, url),
        File.dir?(path),
        do: {url, path}
  end

  # Trusted side of private git dependencies: the agent fetches each git dep
  # in mix.lock into a bare mirror with its own keys; the sandbox clones from
  # the read-only mirror (Sandbox.git_mirror_env/1) and never sees a key.
  # Only https/ssh URLs (Sandbox.valid_git_url?/1) and transports.
  # A failed fetch is not fatal here: deps.get reports the missing dep.
  defp mirror_git_deps(build, dir) do
    if Sandbox.mode() == :on do
      File.mkdir_p!(@git_mirror_root)

      for url <- git_dep_urls(dir) do
        path = Sandbox.mirror_path(@git_mirror_root, url)
        env = %{"GIT_ALLOW_PROTOCOL" => "https:ssh"}

        if File.dir?(path) do
          git_cmd(["--git-dir", path, "fetch", "--prune", "origin"], @build_root, build,
            env_override: env,
            ignore_failure: true
          )
        else
          git_cmd(["clone", "--mirror", "--", url, path], @build_root, build,
            env_override: env,
            ignore_failure: true
          )
        end
      end
    end

    :ok
  end

  @doc """
  Create a tarball inside the sandbox and move it to `final` (trusted).
  `tar_args` follow `-czf <out>`. The output must be a regular file: a
  symlink planted by the build is refused, so no agent file can ship.
  """
  def sandboxed_tarball(build, final, tar_args, cd) do
    out_dir = sandbox_out_dir(build)
    File.mkdir_p!(out_dir)
    out = Path.join(out_dir, Path.basename(final))
    File.rm(out)

    with :ok <- run_cmd("tar", ["-czf", out | tar_args], cd, build) do
      Sandbox.collect_output(out, final)
    end
  end

  # The build's trees (checkout, `_build` cache) are sandbox-writable: before
  # the agent deletes in them, make sure no planted symlink redirects the
  # operation elsewhere (another project's cache, the releases dir).
  defp in_build_tree?(build, path) do
    Sandbox.contained?(project_cache_root(build), path) or
      Sandbox.contained?(project_dir(build.project_slug), path)
  end

  defp cache_rm_rf(build, path) do
    if in_build_tree?(build, path) do
      File.rm_rf(path)
    else
      Logger.warning("refusing to delete #{path}: symlink in path", project: build.project_slug)
      {:error, :symlink_in_path, path}
    end
  end

  # Write a file the sandbox will read, in the agent-owned trusted dir.
  defp write_trusted_file!(build, name, content) do
    dir = sandbox_trusted_dir(build)
    File.mkdir_p!(dir)
    path = Path.join(dir, name)
    File.rm(path)
    File.write!(path, content, [:exclusive])
    path
  end

  # Resolve a bare command name to an absolute path using the build env's
  # PATH. System.cmd/3 resolves bare names against the BEAM's OWN OS PATH
  # (:os.find_executable), NOT the `env:` we pass to the child — so a
  # daemon started without the asdf toolchain on PATH raises :enoent for
  # `mix`/`npm` even though `env` is correct. Resolving here makes command
  # lookup honor the env we actually configured. (rel/env.sh.eex also puts
  # asdf on the daemon PATH; this is the defensive second layer.)
  defp resolve_executable(cmd, env) do
    if String.contains?(cmd, "/") do
      cmd
    else
      path =
        Enum.find_value(env, fn {k, v} -> if k == "PATH", do: v end) ||
          System.get_env("PATH") || ""

      path
      |> String.split(":", trim: true)
      |> Enum.map(&Path.join(&1, cmd))
      |> Enum.find(&File.regular?/1)
      |> Kernel.||(cmd)
    end
  end

  defp build_env(build) do
    base = [
      {"MIX_ENV", "prod"},
      {"HEX_HOME", "#{@build_root}/.hex"},
      {"HOME", "/root"},
      {"ASDF_DIR", @asdf_dir},
      # B-705: point cargo/rustup at the persisted sidecar toolchain (installed
      # by ensure_rust/1) so `mix compile` → rustler → cargo finds it.
      {"CARGO_HOME", @cargo_home},
      {"RUSTUP_HOME", @rustup_home},
      # B-713: pin the exact rustup toolchain for `mix compile`. The sidecar can
      # hold more than one toolchain (1.88 left by the first B-705 pin + 1.97),
      # and no rustup default is configured — so a bare `cargo` proxy fails with
      # "no default configured". Pin it explicitly to @rust_version so crates
      # get the version they need and NIF builds are deterministic.
      {"RUSTUP_TOOLCHAIN", "#{@rust_version}-x86_64-unknown-linux-musl"},
      # B-713: allow cdylib on musl. B-705 switched to a `--default-host musl`
      # rustup toolchain, which defaults to `crt-static` — and a fully-static
      # musl target CANNOT produce a `cdylib`, so EVERY Rustler NIF broke with
      # "target x86_64-unknown-linux-musl does not support these crate types"
      # (the host daemon's own NIF included). Disabling the static-crt feature
      # restores dynamic linking so cdylib NIFs build.
      {"RUSTFLAGS", "-C target-feature=-crt-static"},
      {"PATH", asdf_path()},
      # Compile into the per-project `_build` under the persistent sidecar
      # cache (`/build/_build/<slug>/prod`) so compiled artifacts
      # survive a VM rebuild instead of recompiling from scratch every time.
      # Previously mix compiled into the ephemeral `/build/<slug>/_build`, so
      # only `.hex`/`.mix`/asdf were cached — never `_build` (the expensive
      # part). Per-slug subdir avoids cross-project contamination; if the
      # sidecar isn't mounted the path is just an ephemeral dir (still works).
      {"MIX_BUILD_PATH", mix_build_path(build)}
    ]

    secret_env =
      build.secrets
      |> Enum.map(fn {key, value} -> {to_string(key), to_string(value)} end)

    maybe_write_netrc(build.secrets)

    prepare_ssh_auth([])

    ensure_musl_compat_shim()

    # The build runs code from the repository being built. System.cmd merges
    # the given env OVER the parent env, so without this every variable of the
    # agent itself (control-plane and host-daemon tokens, deploy keys, the
    # host-daemon cookie, DB URLs) would be inherited by `mix compile`, npm or
    # composer scripts. It also stops compile-time config from baking the build
    # host's values (PHX_HOST and friends). Deny by default: everything
    # inherited is unset except a small allowlist; `secret_env` is applied
    # after, so a project's own build-time bindings still arrive.
    #
    # This is a mitigation, not isolation: a build running as root can still
    # read the agent's /proc/<pid>/environ and files. See
    # docs/design/build-sandbox.md.
    explicit = base |> Enum.map(&elem(&1, 0))

    toolchain =
      toolchain_env(project_dir(build.project_slug), BuildAgent.Profiles.Common.stack_of(build))

    cleared =
      inherited_env_unsets(
        System.get_env(),
        explicit ++ Enum.map(toolchain, &elem(&1, 0)) ++ Enum.map(secret_env, &elem(&1, 0))
      )

    base ++ toolchain ++ cleared ++ secret_env
  end

  # Inherited variables a build may see: locale, timezone, proxy and CA
  # settings. Everything else from the agent's environment is unset.
  @inherited_env_allowlist ~w(LANG LANGUAGE TZ TERM USER LOGNAME SHELL TMPDIR
                               SSL_CERT_FILE SSL_CERT_DIR HEX_MIRROR HEX_CACERTS_PATH
                               http_proxy https_proxy no_proxy
                               HTTP_PROXY HTTPS_PROXY NO_PROXY)

  @doc """
  `{name, nil}` pairs that unset every variable of `parent_env` except the
  allowlist, `LC_*` locale variables, and the names in `keep` (variables the
  pipeline sets itself).
  """
  @spec inherited_env_unsets(%{String.t() => String.t()}, [String.t()]) ::
          [{String.t(), nil}]
  def inherited_env_unsets(parent_env, keep) do
    keep = MapSet.new(keep ++ @inherited_env_allowlist)

    for {name, _} <- parent_env,
        not MapSet.member?(keep, name),
        not String.starts_with?(name, "LC_"),
        do: {name, nil}
  end

  # musl (Alpine) doesn't ship <sys/unistd.h>, but picosat_elixir and other C
  # NIFs #include it. glibc has it. The static build VM created this shim via
  # the build_container Ansible role; a reconciler-managed VM bakes from the
  # prebaked base which has no such hook, so ensure it here (idempotent, runs
  # every build). linux-headers (in packages) is necessary but not sufficient —
  # it does not provide sys/unistd.h.
  defp ensure_musl_compat_shim do
    path = "/usr/include/sys/unistd.h"

    unless File.exists?(path) do
      File.mkdir_p!("/usr/include/sys")
      File.write!(path, "#include <unistd.h>\n")
    end
  end

  defp maybe_write_netrc(secrets) when is_map(secrets) do
    case Map.get(secrets, "GITHUB_TOKEN") || Map.get(secrets, :GITHUB_TOKEN) do
      nil ->
        :ok

      token ->
        netrc_path = "/root/.netrc"
        content = "machine github.com\nlogin x-access-token\npassword #{token}\n"
        SecureFile.write!(netrc_path, content)
    end
  end

  defp maybe_write_netrc(_), do: :ok

  # Materialize per-repo GitHub deploy keys delivered via the sealed bundle
  # into /root/.ssh/deploy_key_<slug> files, which setup_github_ssh_auth then
  # wires into SSH host aliases + git insteadOf rewrites.
  #
  # Delivery path: ops_center Secret (build_agent/deploy_key_<slug>) → :bundle
  # ContainerBinding (env var DEPLOY_KEY_<SLUG>) → OpsCenter.Runtime applies it to
  # the OS env at boot → here we write it to a file (git/ssh need files). This
  # is the reproducible replacement for hand-staging keys onto the sidecar: a
  # fresh VM (or rebuilt sidecar) re-materializes them from its boot bundle.
  defp materialize_deploy_keys(opts) do
    ssh_dir = Keyword.get(opts, :ssh_dir, @ssh_dir)

    Keyword.get_lazy(opts, :env, &System.get_env/0)
    |> Enum.filter(fn {k, v} -> String.starts_with?(k, "DEPLOY_KEY_") and is_binary(v) end)
    |> Enum.each(fn {k, pem} ->
      if String.trim(pem) != "" do
        slug = k |> String.replace_prefix("DEPLOY_KEY_", "") |> String.downcase()
        path = Path.join(ssh_dir, "deploy_key_#{slug}")
        File.mkdir_p!(ssh_dir)
        SecureFile.write!(path, SshKey.normalize(pem))
      end
    end)
  end

  # GitHub's published SSH host keys (docs.github.com, "GitHub's SSH key
  # fingerprints"): ED25519 SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU,
  # ECDSA SHA256:p2QAMXNIC1TJYWeIOttrVc98/R1BUFWu3/LiyKgUfQM,
  # RSA SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s.
  # Pinned so a fresh build VM never trusts whatever key answers first.
  # Other git servers: config :build_agent, :extra_known_hosts.
  @github_known_hosts """
  github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
  github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=
  github.com ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk=
  """

  @doc "The GitHub organisation whose private repos deploy keys route to (`:github_org`)."
  def github_org, do: Application.get_env(:build_agent, :github_org)

  @doc "Pinned known_hosts body: GitHub's published keys plus `:extra_known_hosts`."
  def pinned_known_hosts do
    case Application.get_env(:build_agent, :extra_known_hosts) do
      extra when is_binary(extra) and extra != "" ->
        @github_known_hosts <> String.trim_trailing(extra) <> "\n"

      _ ->
        @github_known_hosts
    end
  end

  # Wire up GitHub SSH auth from the per-repo deploy keys present in
  # /root/.ssh. mix resolves `github:` deps as HTTPS, but the build VM has no
  # HTTPS token — it authenticates over SSH with deploy keys. For every
  # /root/.ssh/deploy_key_<name> we (1) add an SSH host alias
  # `github-<name>` → github.com using that key, and (2) add a git insteadOf
  # rewrite so `https://github.com/<org>/<name>` fetches route through the
  # alias. Covers both the project's own repo (clone) and private github deps
  # (e.g. ops_center_runtime) regardless of which project is building.
  #
  # Reproducible + self-provisioning: runs on every build, so a fresh
  # reconciler-managed VM (whose sidecar ssh dir has only the keys) wires
  # itself up with no manual step. Mirrors the static VM's init-extra.sh.
  defp setup_github_ssh_auth(opts) do
    ssh_dir = Keyword.get(opts, :ssh_dir, @ssh_dir)

    names =
      case File.ls(ssh_dir) do
        {:ok, files} ->
          files
          |> Enum.filter(&String.starts_with?(&1, "deploy_key_"))
          |> Enum.reject(&String.ends_with?(&1, ".pub"))
          |> Enum.map(&String.replace_prefix(&1, "deploy_key_", ""))

        _ ->
          []
      end

    known_hosts = Path.join(ssh_dir, "known_hosts_pinned")
    File.mkdir_p!(ssh_dir)
    File.write!(known_hosts, pinned_known_hosts())
    File.chmod!(known_hosts, 0o644)

    write_ssh_aliases(ssh_dir, names, known_hosts)
    write_git_insteadof(names, Keyword.get(opts, :gitconfig, @gitconfig))
  end

  @doc "The ssh_config block for one deploy-key host alias (strict host keys)."
  def ssh_alias_block(ssh_dir, name, known_hosts_path) do
    "\nHost github-#{name}\n  HostName github.com\n  User git\n" <>
      "  IdentityFile #{ssh_dir}/deploy_key_#{name}\n" <>
      "  IdentitiesOnly yes\n" <>
      "  StrictHostKeyChecking yes\n" <>
      "  UserKnownHostsFile #{known_hosts_path}\n"
  end

  defp write_ssh_aliases(ssh_dir, names, known_hosts) do
    config_path = Path.join(ssh_dir, "config")

    existing =
      case File.read(config_path) do
        {:ok, content} -> content
        {:error, _} -> ""
      end

    updated = ssh_config_with_aliases(existing, ssh_dir, names, known_hosts)

    if updated != existing do
      SecureFile.write!(config_path, updated)
    end
  end

  @doc """
  Rewrites the managed `Host github-*` blocks of an ssh_config body from the
  deploy keys present, keeping every other entry. Regenerating (rather than
  appending when absent) migrates older blocks that trusted the first host key
  seen.
  """
  def ssh_config_with_aliases(existing, ssh_dir, names, known_hosts) do
    kept = Regex.replace(~r/\n?Host github-[^\n]*\n(?:[ \t]+[^\n]*\n?)*/, existing, "")

    Enum.reduce(names, kept, fn name, acc ->
      acc <> ssh_alias_block(ssh_dir, name, known_hosts)
    end)
  end

  # /root/.gitconfig is fully derived from the deploy keys present, so it's
  # safe to (idempotently) rewrite it each build.
  defp write_git_insteadof(names, gitconfig) do
    File.write!(gitconfig, git_insteadof_config(names, github_org()))
  end

  @doc """
  The `/root/.gitconfig` body that routes every private-repo URL shape to that
  repo's own deploy key via its `github-<name>` SSH alias.

  A mix dep can name the same private repo in more than one shape —
  `{:ops_center_runtime, github: "org/name"}` (which mix resolves to
  `https://github.com/org/name.git`) or
  `{:ops_center_runtime, git: "git@github.com:org/name.git"}`. Only the https shape
  used to be rewritten, so an ssh-shape dep went to literal `github.com`, where
  the build VM configures no identity at all, and died with
  `Permission denied (publickey)` — a gap that stayed invisible while a
  personal user key sat in `/root/.ssh` acting as a catch-all credential, and
  surfaced the moment a repo using the ssh shape built without it.

  Rewriting is the only available fix: GitHub binds a deploy key to exactly one
  repo and rejects reuse with `key is already in use`, so a project's own key
  can never be *granted* read on a shared dep like `ops_center_runtime`. The
  dedicated `deploy_key_ops_center_runtime` already holds that read — the URL just
  has to reach it.

  B-5: every rule ends in `.git`. git matches `insteadOf` by prefix with no
  end anchor, so a bare `https://github.com/org/web` would also send
  `https://github.com/org/webapp.git` to `web`'s key, where GitHub refuses it.
  mix's `github:` option always resolves to the `.git` form. A private `git:`
  dep has to be spelled with `.git` to reach its deploy key. The project's
  own clone does not use these rules (`clone_url/2` writes the alias URL).
  """
  def git_insteadof_config(_names, nil), do: ""

  def git_insteadof_config(names, org) do
    Enum.map_join(names, fn name ->
      alias_url = "git@github-#{name}:#{org}/#{name}.git"

      rewrites =
        Enum.map_join(
          [
            "https://github.com/#{org}/#{name}.git",
            "git@github.com:#{org}/#{name}.git",
            "ssh://git@github.com/#{org}/#{name}.git"
          ],
          fn from -> "\tinsteadOf = #{from}\n" end
        )

      "[url \"#{alias_url}\"]\n" <> rewrites
    end)
  end

  defp asdf_path do
    # Include asdf shims, cargo (Rust), and standard paths. The sidecar rustup
    # toolchain (@cargo_home, B-705) goes first so its pinned rustc wins over
    # apk's 1.83 at /usr/bin; /root/.cargo/bin stays as a legacy fallback.
    [
      "#{@cargo_home}/bin",
      "/root/.cargo/bin",
      "/root/.asdf/shims",
      "/root/.asdf/bin",
      "/usr/local/sbin",
      "/usr/local/bin",
      "/usr/sbin",
      "/usr/bin",
      "/sbin",
      "/bin"
    ]
    |> Enum.join(":")
  end

  # B-121: build-time preflight — surface (and, once curated, fail on) a shell-out
  # to a system binary the target image doesn't provide. The 2026-06-08 findmnt
  # crash-loop class: System.cmd("findmnt") raised :enoent at startup → BEAM
  # crash-loop → hours of 503 with a GREEN build. Statically extract literal
  # binary names from lib/, resolve them against the ACTUAL prebaked base image
  # (Fusebox.Image.missing_binaries_for_slug), and report each missing binary +
  # call site. A `.preflight-allow` file (one binary per line, repo root) opts out
  # intentionally-optional/guarded calls.
  #
  # ADVISORY for now (manifest §1.6 visibility-before-action): warns loudly but
  # never fails — flipping to hard-fail requires first curating each project's
  # `.preflight-allow` from this output (existing projects call guarded binaries,
  # e.g. a rescued findmnt call, that must not false-block; build_agent
  # itself shells out to many tools). Fail-safe: a check error skips, never blocks.
  defp preflight_binaries(%{deploy_mode: :bare_metal} = build) do
    # Bare-metal projects (fusebox) don't run in a VM image — the binary check
    # would resolve against runtime-base, which lacks their tools. Skip.
    {:ok, build}
  end

  defp preflight_binaries(build) do
    repo = project_dir(build.project_slug)
    calls = scan_binary_calls(Path.join(repo, "lib"))
    allow = read_preflight_allow(repo)

    binaries =
      calls
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(allow, &1))

    if binaries == [] do
      {:ok, build}
    else
      case BuildAgent.HostDaemonClient.missing_binaries(build.project_slug, binaries) do
        {:ok, []} ->
          progress(
            build,
            :building,
            "==> Preflight: #{length(binaries)} binary call(s) all present in the image"
          )

          {:ok, build}

        {:ok, missing} ->
          missing_set = MapSet.new(missing)

          sites =
            calls
            |> Enum.filter(fn {b, _} -> MapSet.member?(missing_set, b) end)
            |> Enum.map(fn {b, loc} -> "#{b} (#{loc})" end)
            |> Enum.uniq()
            |> Enum.join("; ")

          msg =
            "PREFLIGHT WARNING (B-121, advisory): code calls system binary not in the " <>
              "image: #{sites} — add the package to `packages`, or guard the call and add " <>
              "the binary to `.preflight-allow`"

          progress(build, :building, "==> #{msg}")
          Logger.warning("preflight: #{msg}")
          {:ok, build}

        {:error, reason} ->
          Logger.warning("preflight: binary check skipped (#{inspect(reason)})")

          progress(
            build,
            :building,
            "==> Preflight skipped (image check unavailable): #{inspect(reason)}"
          )

          {:ok, build}
      end
    end
  end

  @binary_call_patterns [
    ~r/System\.cmd\(\s*"([A-Za-z0-9_.\/-]+)"/,
    ~r/System\.find_executable\(\s*"([A-Za-z0-9_.\/-]+)"/
  ]

  @doc false
  # Statically extract {binary, "lib/rel/path.ex:line"} call sites from .ex files
  # under `lib_dir`. Literal first-arg only (dynamic names skipped — no false
  # positives); full-line comments ignored. Public for unit testing.
  def scan_binary_calls(lib_dir) do
    parent = Path.dirname(lib_dir)

    Path.wildcard(Path.join(lib_dir, "**/*.ex"))
    |> Enum.flat_map(fn file ->
      rel = Path.relative_to(file, parent)

      file
      |> File.read!()
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reject(fn {line, _} -> String.starts_with?(String.trim_leading(line), "#") end)
      |> Enum.flat_map(fn {line, lineno} ->
        Enum.flat_map(@binary_call_patterns, fn re ->
          re
          |> Regex.scan(line)
          |> Enum.map(fn [_, bin] -> {bin, "#{rel}:#{lineno}"} end)
        end)
      end)
    end)
    |> Enum.uniq()
  end

  defp read_preflight_allow(repo_dir) do
    case File.read(Path.join(repo_dir, ".preflight-allow")) do
      {:ok, content} ->
        content
        |> String.split("\n", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
        |> MapSet.new()

      {:error, _} ->
        MapSet.new()
    end
  end

  @doc "Checkout directory for a project slug (shared with Profiles.*)."
  def project_dir(project_slug), do: Path.join(@build_root, project_slug)

  @doc "Directory finished tarballs are written to (shared with Profiles.*)."
  def releases_dir, do: @releases_dir

  @doc "Build-side scratch root (shared with Profiles.*)."
  def build_root, do: @build_root

  @doc "Run a command through the pipeline's logging runner (shared with Profiles.*)."
  def run_command(cmd, args, cd, build, opts \\ []), do: run_cmd(cmd, args, cd, build, opts)

  # The per-project PRIVATE build parent on the sidecar cache. Nothing compiles
  # here directly — `mix_build_path/1` puts the env dir one level below it.
  #
  # B-717: this level of nesting is load-bearing, not cosmetic. Mix's clean tasks
  # glob `Path.dirname(Mix.Project.build_path())` on the assumption that the
  # parent holds only ENVIRONMENTS OF ONE PROJECT (`_build/dev`, `_build/prod`).
  # `Mix.Tasks.Deps.Clean` (elixir 1.19.5, deps.clean.ex:36) builds
  # `<dirname>/*/lib`, enumerates every app dir under it as a candidate dep,
  # subtracts only the CURRENT project's resolved deps, and `rm -rf`s the rest.
  # While every project compiled straight into `/build/_build/<slug>`, that
  # dirname was the SHARED `/build/_build`, so build_agent's own
  # `mix deps.clean --unused` (prune_unused_deps, run every build) deleted every
  # app dir in EVERY other project's cache that wasn't also a build_agent dep.
  # Observed: another project's `lib/` went 118 entries → 17 (build_agent's
  # dep set) the minute a build_agent self-build ran, taking that project's
  # own app dir and its 1.8 GB Rustler cargo target dir with it.
  #
  # With the env dir nested, dirname is `/build/_build/<slug>` and the `*/lib`
  # glob can only ever match this project's own environments — which is exactly
  # what Mix intends. Keep it that way: never set MIX_BUILD_PATH to a directory
  # whose parent is shared with another project.
  defp project_cache_root(%{project_slug: slug}), do: Path.join([@build_root, "_build", slug])

  # The real per-project Mix build path on the sidecar cache — the single source
  # of truth for both MIX_BUILD_PATH (compile/release output) and the cleanup
  # that prunes its release staging + internal tarballs. NOT <project>/_build.
  # The `prod` leaf mirrors MIX_ENV, the same shape Mix uses natively.
  # Public for unit testing.
  @doc false
  def mix_build_path(build), do: Path.join(project_cache_root(build), "prod")

  # Base directory that holds the built release(s). `mix release` writes to
  # `$MIX_BUILD_PATH/rel/<name>`, and `build_env/1` sets MIX_BUILD_PATH to
  # `/build/_build/<slug>/prod` so compiled artifacts persist on the sidecar
  # cache across VM rebuilds. The release therefore lives at
  # `/build/_build/<slug>/prod/rel`, NOT the default
  # `/build/<slug>/_build/prod/rel`. The tarball/beam steps must read from here
  # or they 404 the release — the f32945b regression that added MIX_BUILD_PATH
  # for caching but left the release readers on the old default path (fleet-wide
  # build outage).
  defp release_base(build), do: Path.join(mix_build_path(build), "rel")

  # --- Output Streaming & Callbacks ---

  # B-314: per-stream cap on lines shipped above :debug, so a verbose warning
  # storm can't flood VictoriaLogs (the full transcript is still in the build UI's
  # live log via post_live_log/2).
  @max_shipped_build_lines 200

  defp stream_output(build, output) when is_binary(output) and byte_size(output) > 0 do
    # Normalise line endings: git/hex progress uses \r to overwrite in-place.
    # Split on \r too so each progress update becomes its own line instead of
    # one giant string that wastes the log_tail ring buffer and buries
    # later steps (compile, assets) behind deps progress noise.
    lines =
      output
      |> String.replace("\r\n", "\n")
      |> String.replace("\r", "\n")
      |> String.split("\n", trim: true)
      |> Enum.reject(&(String.trim(&1) == ""))

    # B-314: classify each line so compiler/rustc ERROR/WARNING lines reach
    # VictoriaLogs (the logger ships at :info+, so plain debug lines were dropped
    # → a failing build's diagnostics were invisible in VL, only in the build UI's
    # live log). Routine output stays :debug (not shipped → no flood). Tagged
    # component:build + build_id so it joins the deploy timeline (B-313) once
    # build_agent ships JSON via ops_center (option b). Cap shipped (non-debug) lines
    # per call so a pathological warning storm can't flood VL.
    Enum.reduce(lines, 0, fn line, shipped ->
      case build_line_level(line) do
        :debug ->
          Logger.debug("[build:#{build.id}] #{line}")
          shipped

        level when shipped < @max_shipped_build_lines ->
          Logger.log(level, "[build:#{build.id}] #{line}", build_id: build.id, component: "build")
          shipped + 1

        _level ->
          Logger.debug("[build:#{build.id}] #{line}")
          shipped
      end
    end)

    post_live_log(build, lines)
    progress(build, :building, output)
  end

  defp stream_output(_build, _output), do: :ok

  # B-314: route compiler/rustc errors + warnings to a shipped level; everything
  # else stays :debug (dropped before the handlers, so routine build chatter
  # doesn't flood VL).
  defp build_line_level(line) do
    cond do
      line =~ ~r/error\[|error:|\*\* \(|Compilation error|could not compile|failed/i -> :error
      line =~ ~r/warning:/i -> :warning
      true -> :debug
    end
  end

  # Step lifecycle events, logged at debug level. (The former push-mode
  # callback that streamed these to the control plane is gone; the live log
  # and step timings reach the control plane via post_live_log/post_live_step.)
  defp push_telemetry(build, phase, event, metadata) do
    Logger.debug(
      "[build #{build.id}] #{phase}.#{event} #{inspect(metadata)}",
      project: build.project_slug
    )
  end

  defp progress(build, _status, message) do
    if message && message != "" do
      Logger.debug("[build #{build.id}] #{message}", project: build.project_slug)
    end

    :ok
  end

  defp mark_step_completed(build, name, duration_ms) do
    completed =
      (build.steps_completed || []) ++
        [
          %{
            "step" => name,
            "completed_at" => DateTime.utc_now(),
            "duration_ms" => duration_ms
          }
        ]

    {:ok, updated} = BuildTracker.update_build(build.id, %{steps_completed: completed})
    post_live_step(updated, name)
    updated
  end

  defp post_live_step(%{build_queue_id: nil}, _name), do: :ok

  defp post_live_step(build, name) do
    OpsCenterClient.post_build_step(build.build_queue_id, name, build.steps_completed || [])
    :ok
  end

  defp post_live_log(%{build_queue_id: nil}, _lines), do: :ok
  defp post_live_log(_build, []), do: :ok

  defp post_live_log(build, lines) do
    OpsCenterClient.post_build_log(build.build_queue_id, lines)
    :ok
  end
end
