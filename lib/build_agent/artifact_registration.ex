defmodule BuildAgent.ArtifactRegistration do
  @moduledoc """
  Orchestrates the build-side lifecycle of a content-addressed artifact.

  See `docs/future-architecture.md` (Phase 2) and
  `BuildAgent.OpsCenterClient` for the wire contract.

  Lifecycle (per build):

      1. The build pipeline produces an `.ext4` on the Fusebox host
         filesystem (image-inject runs there; the build VM has no
         direct access).
      2. RPC `Fusebox.ControlPlane.register_artifact/3` to:
           - stream-sha256 the file,
           - copy it to the canonical content-addressed path
             `/var/lib/firecracker/artifacts/<slug>/<sha>.ext4`,
           - re-hash to defend against silent corruption,
           - return `%{artifact_hash, artifact_path, size_bytes}`.
      3. POST `/api/internal/artifacts` with `status: "building"` and
         the returned hash + size_bytes.
      4. POST `/api/internal/artifacts/:hash/present_on` for the build
         host (and any additional servers — Fusebox handles cross-host
         distribution separately, but we tag optimistically; the
         reconciler corrects reality if any are wrong).
      5. POST `/api/internal/artifacts/:hash/status` `"ready"`.
      6. On any RPC / I/O failure: POST `:hash/status` `"failed"`
         (when we know the hash) or just log and return.

  All steps are best-effort: any HTTP / RPC / I/O failure is logged
  but **never raised**. The reconciler observes the missing/incomplete
  row and stays in `:await_artifact`; humans can re-trigger.

  The previous implementation reached into Fusebox via
  `Fusebox.Shell.exec` to run `sha256sum` + `cp`. That coupling has
  been replaced by a single typed RPC; see
  `BuildAgent.FuseboxControlPlaneClient`.
  """

  require Logger

  alias BuildAgent.OpsCenterClient

  @doc false
  # Resolve the (test-overridable) module that talks to Fusebox.
  def control_plane_client do
    Application.get_env(
      :build_agent,
      :fusebox_control_plane_client,
      BuildAgent.FuseboxControlPlaneClient
    )
  end

  @doc """
  Register a build that has just produced an `.ext4` at `source_path`
  on the Fusebox host.

  Performs the full success sequence: RPC-register on host → mark
  present_on for the build host (and additional servers) → mark status
  ready. Each step swallows its own errors and logs warnings.

  ## Required opts
    * `:project_slug`
    * `:source_path` — path to the `.ext4` on the Fusebox host filesystem
    * `:build_server_name` — e.g. `"node-a"` — recorded in present_on_servers

  ## Optional opts
    * `:fusebox_node` — explicit Fusebox node atom; falls back to
      `BuildAgent.HostDaemonClient.default_node/0`.
    * `:source_ref`, `:source_branch`
    * `:additional_servers` — list of other servers the file is also on
    * `:build_started_at`, `:build_finished_at` — `DateTime` or ISO 8601 string

  Returns `{:ok, hash}` on success, `{:error, reason}` on a failure
  that prevented even the initial RPC registration. Either way the
  caller should continue — the legacy pipeline is the source of truth
  during cutover.
  """
  def register_successful_build(opts) when is_list(opts) do
    register_successful_build(Map.new(opts))
  end

  def register_successful_build(opts) when is_map(opts) do
    t0 = System.monotonic_time(:millisecond)
    project_slug = Map.get(opts, :project_slug, "unknown")

    result =
      with {:ok, project_slug} <- fetch(opts, :project_slug),
           {:ok, source_path} <- fetch(opts, :source_path),
           {:ok, build_server_name} <- fetch(opts, :build_server_name),
           {:ok, %{artifact_hash: hash, size_bytes: size_bytes}} <-
             register_on_host(project_slug, source_path, opts) do
        Logger.info(
          "OpsCenter artifact: registered #{project_slug} sha256=#{String.slice(hash, 0..11)}… (#{size_bytes} bytes)"
        )

        # B-005: emit [:build_agent, :artifact, :copy] on successful host registration.
        :telemetry.execute(
          [:build_agent, :artifact, :copy],
          %{duration_ms: System.monotonic_time(:millisecond) - t0, bytes: size_bytes},
          %{slug: project_slug, hash: hash, outcome: :ok}
        )

        %{
          project_slug: project_slug,
          artifact_hash: hash,
          artifact_kind: opts[:artifact_kind],
          source_ref: opts[:source_ref],
          source_branch: opts[:source_branch],
          # B-738: the artifact's commit range. nil throughout means the range
          # is unknown, which is NOT the same as an empty range.
          source_ref_from: opts[:source_ref_from],
          commit_count: opts[:commit_count],
          changed_paths: opts[:changed_paths],
          tickets: opts[:tickets],
          # B-4874: the signed release tag this was built from, if verified.
          release_tag: opts[:release_tag],
          release_tag_signer: opts[:release_tag_signer],
          # B-5263: the app's .opscenter/anonymise.yml at this commit.
          anonymise_rules: opts[:anonymise_rules],
          size_bytes: size_bytes,
          status: "building",
          build_started_at: encode_dt(opts[:build_started_at]),
          build_finished_at: encode_dt(opts[:build_finished_at])
        }
        # B-43: keep "no cron file" (nil) distinct from a caller that never read one.
        |> Map.merge(Map.take(opts, [:cron_file]))
        |> OpsCenterClient.register()

        # B-005: emit [:build_agent, :deploy, :step] for OpsCenter registration.
        :telemetry.execute(
          [:build_agent, :deploy, :step],
          %{duration_ms: 0},
          %{project: project_slug, step: :register_artifact, outcome: :ok}
        )

        OpsCenterClient.mark_present_on(project_slug, hash, build_server_name)

        Enum.each(List.wrap(opts[:additional_servers] || []), fn srv ->
          OpsCenterClient.mark_present_on(project_slug, hash, srv)
        end)

        OpsCenterClient.mark_status(project_slug, hash, :ready)

        {:ok, hash}
      else
        {:error, reason} ->
          Logger.warning("OpsCenter artifact: registration aborted: #{inspect(reason)}")

          :telemetry.execute(
            [:build_agent, :artifact, :copy],
            %{duration_ms: System.monotonic_time(:millisecond) - t0, bytes: 0},
            %{slug: project_slug, hash: nil, outcome: :error}
          )

          {:error, reason}
      end

    result
  rescue
    err ->
      Logger.warning(
        "OpsCenter artifact: registration crashed: #{Exception.message(err)} — continuing"
      )

      {:error, :crash}
  end

  @doc """
  Mark a previously-registered artifact as failed. Safe to call when no
  prior registration happened (the controller will return 404; we log and
  swallow).
  """
  def register_failed_build(project_slug, artifact_hash)
      when is_binary(project_slug) and is_binary(artifact_hash) do
    OpsCenterClient.mark_status(project_slug, artifact_hash, :failed)
  end

  # --- Internals ---

  defp register_on_host(project_slug, source_path, opts) do
    # Outer opts go to the wrapper (`:fusebox_node` selects the target
    # node); `:rpc_opts` are forwarded into Fusebox.ControlPlane.register_artifact/3
    # itself (where `:extension` flips the canonical artifact path
    # from <hash>.ext4 to <hash>.<extension>).
    inner_rpc_opts =
      []
      |> maybe_put(:extension, opts[:extension])

    wrapper_opts =
      []
      |> maybe_put(:fusebox_node, opts[:fusebox_node])
      |> Keyword.put(:rpc_opts, inner_rpc_opts)

    control_plane_client().register_artifact(project_slug, source_path, wrapper_opts)
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp fetch(map, key) do
    case Map.get(map, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, {:missing, key}}
    end
  end

  defp encode_dt(nil), do: nil
  defp encode_dt(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp encode_dt(s) when is_binary(s), do: s
  defp encode_dt(_), do: nil
end
