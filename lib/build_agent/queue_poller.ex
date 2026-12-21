defmodule BuildAgent.QueuePoller do
  @moduledoc """
  Pull-mode build worker.

  Polls OpsCenter's `/api/internal/build-queue/claim` every
  `@interval_ms`. On a successful claim, runs the existing
  `BuildAgent.BuildPipeline.run/1` for that build, then reports
  `:done` (with the artifact hash from the pipeline's
  `register_artifact` step) or `:failed` (with the error message)
  back to OpsCenter.

  Per-project serialization is enforced server-side: only one
  `:building` row exists per project at a time. The poller itself
  just claims whatever's queued.

  **This poller has a single in-flight slot** and does not claim while
  it is occupied, so a poll is an assertion of idleness. OpsCenter's
  `OpsCenter.ControlPlane.BuildClaim` DEPENDS on that: it re-offers a
  `:building` row already claimed by the polling worker, on the grounds
  that an idle agent owning one is proof its claim ACK was lost (B-926).
  See the `in_flight` tick clause below and
  `test/build_agent/queue_poller_idle_only_test.exs`.

  This module replaces the old push-driven HTTP `POST /builds`
  dispatch entry point, which — along with the whole `BuildAgent.Router`
  + Bandit listener — was removed in B-135. The build_agent has no HTTP
  surface; claiming is purely this pull loop.

  """

  use GenServer

  alias BuildAgent.{BuildPipeline, BuildTracker, OpsCenterClient}

  require Logger

  @default_interval_ms 5_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Stop claiming NEW builds (self-drain, B-387). The in-flight build, if any,
  runs to completion; the tick loop stays alive so `resume/0` re-arms it.
  Wired from `BuildAgent.Drain.on_drain/0`.
  """
  def pause, do: GenServer.cast(__MODULE__, :pause)

  @doc "Resume claiming builds after a cancelled drain. Wired from `BuildAgent.Drain.on_resume/0`."
  def resume, do: GenServer.cast(__MODULE__, :resume)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @default_interval_ms)
    enabled = Application.get_env(:build_agent, :queue_poller_enabled, true)

    if enabled, do: schedule_tick(interval)

    # B-135: confirm the poller actually starts + which ops_center URL it will
    # claim from (a wedge that never starts the poller, or claims a stale URL,
    # was invisible during the 2026-06-09 incident).
    Logger.info(
      "QueuePoller init: enabled=#{enabled} interval=#{interval}ms ops_center=#{OpsCenterClient.base_url_for_log()}"
    )

    {:ok, %{interval: interval, enabled: enabled, paused: false, in_flight: nil}}
  end

  @impl true
  def handle_info(:tick, %{enabled: false} = state), do: {:noreply, state}

  # B-387 self-drain: paused → keep the loop alive but claim nothing, so the
  # outgoing VM quiesces to idle (an in-flight build still finishes on its Task).
  def handle_info(:tick, %{paused: true} = state) do
    schedule_tick(state.interval)
    {:noreply, state}
  end

  # Single in-flight slot: while the build task is alive we tick but do NOT
  # claim. ops_center B-926's unconditional re-offer is only safe because of
  # this — do not add a second slot or poll mid-build without first making the
  # server-side re-offer conditional on a build id carried in the poll.
  # `test/build_agent/queue_poller_idle_only_test.exs` is the tripwire.
  def handle_info(:tick, %{in_flight: pid} = state) when is_pid(pid) do
    if Process.alive?(pid) do
      schedule_tick(state.interval)
      {:noreply, state}
    else
      schedule_tick(state.interval)
      {:noreply, %{state | in_flight: nil}}
    end
  end

  def handle_info(:tick, state) do
    case OpsCenterClient.claim_next_build() do
      {:ok, payload} ->
        pid = start_build(payload)
        schedule_tick(state.interval)
        {:noreply, %{state | in_flight: pid}}

      :none ->
        schedule_tick(state.interval)
        {:noreply, state}

      :error ->
        # Transport error or auth issue. Backoff via the same interval
        # so we don't hammer OpsCenter while it's down.
        schedule_tick(state.interval)
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_cast(:pause, state), do: {:noreply, %{state | paused: true}}
  # The tick loop stays armed while paused (see the paused :tick clause), so
  # clearing the flag is enough — the next tick claims again.
  def handle_cast(:resume, state), do: {:noreply, %{state | paused: false}}

  defp schedule_tick(ms), do: Process.send_after(self(), :tick, ms)

  defp start_build(payload) do
    queue_id = payload["build_queue_id"] || payload[:build_queue_id]

    case prepare(payload) do
      {:ok, params} ->
        {:ok, build} = BuildTracker.create_build(params)

        {:ok, pid} =
          Task.Supervisor.start_child(BuildAgent.TaskSupervisor, fn ->
            run_and_report(build.id, queue_id)
          end)

        pid

      {:error, {_field, reason}} ->
        Logger.error("QueuePoller: refusing claim #{inspect(queue_id)}: #{reason}")
        OpsCenterClient.mark_build_failed(queue_id, "claim refused: #{reason}")
        nil
    end
  end

  @doc """
  How a finished build is reported to the queue. A build without a registered
  artifact hash cannot be promoted by the reconciler, so it is reported as a
  failure with a reason instead of being marked done with a placeholder (which
  hid registration outages behind green queue rows).
  """
  @spec completion_outcome(String.t() | nil) :: {:done, String.t()} | {:failed, String.t()}
  def completion_outcome(hash) when is_binary(hash) and hash != "", do: {:done, hash}

  def completion_outcome(_),
    do: {:failed, "artifact registration failed: build produced no registered artifact hash"}

  @doc """
  Turns a claim payload into build params, refusing it when any field that
  reaches git or the filesystem is malformed (see `BuildAgent.ClaimValidation`).
  """
  @spec prepare(map()) :: {:ok, map()} | {:error, {atom(), String.t()}}
  def prepare(payload) do
    params = payload_to_params(payload)

    case BuildAgent.ClaimValidation.validate(params) do
      :ok -> {:ok, params}
      error -> error
    end
  end

  defp run_and_report(build_id, queue_id) do
    do_run_and_report(build_id, queue_id)
  rescue
    err ->
      report_crash(queue_id, build_id, Exception.message(err), __STACKTRACE__)
  catch
    kind, reason ->
      report_crash(queue_id, build_id, "#{inspect(kind)} #{inspect(reason)}", __STACKTRACE__)
  end

  # A pipeline crash (an uncaught raise/exit inside BuildPipeline.run) used
  # to leave the build_queue row stuck `:building` until StaleBuildReaper
  # killed it 900s later — a silent timeout with no attributed error
  # (2026-06-03 incident). Marking the row `:failed` here turns any crash
  # into a fast, named failure that unblocks the per-project FIFO immediately.
  defp report_crash(queue_id, build_id, msg, stacktrace) do
    Logger.error(
      "QueuePoller: build #{build_id} crashed: #{msg}\n" <>
        Exception.format_stacktrace(stacktrace)
    )

    OpsCenterClient.mark_build_failed(queue_id, "build crashed: #{msg}")
  end

  defp do_run_and_report(build_id, queue_id) do
    BuildPipeline.run(build_id)

    case BuildTracker.get_build(build_id) do
      {:ok, %{status: status, artifact_hash: hash} = build}
      when status in [:deploying, :completed] ->
        # B-057: capture dep manifest after successful build, before marking done.
        # Best-effort: failures are swallowed so they never block queue completion.
        maybe_post_dep_manifest(build, queue_id)

        case completion_outcome(hash) do
          {:done, hash} -> OpsCenterClient.mark_build_done(queue_id, hash)
          {:failed, reason} -> OpsCenterClient.mark_build_failed(queue_id, reason)
        end

      {:ok, %{status: :failed, error: err}} ->
        OpsCenterClient.mark_build_failed(queue_id, err || "unknown")

      {:ok, %{status: other}} ->
        Logger.warning(
          "QueuePoller: unexpected status=#{other} for build_id=#{build_id}; not marking queue row"
        )

      _ ->
        Logger.warning("QueuePoller: missing build #{build_id}; not marking queue row")
    end
  end

  # Translate the OpsCenter claim payload into the param shape
  # `BuildTracker.create_build/1` expects. Atom keys throughout to
  # match the existing struct's accessor pattern.
  defp payload_to_params(payload) do
    %{
      project_slug: get(payload, "project_slug"),
      branch: get(payload, "source_branch"),
      version: build_version(),
      # Prefer the normalized URL the controller now provides; fall back
      # to the raw `repo` for any older payload shape.
      repo_url: get(payload, "repo_url") || get(payload, "repo"),
      deployment_id: get(payload, "build_queue_id"),
      secrets: %{},
      vm_ip: get(payload, "vm_ip"),
      domain: get(payload, "domain"),
      domains: get(payload, "domains") || [],
      health_path: get(payload, "health_path") || "/health",
      memory: get(payload, "memory_mb") || 512,
      cpu: get(payload, "cpu_units") || 1,
      disk_size_mb: get(payload, "disk_size_mb") || 512,
      port: get(payload, "port") || 4000,
      release_name: get(payload, "release_name") || get(payload, "project_slug"),
      release_module: get(payload, "release_module"),
      run_migrations: true,
      server_name: List.first(get(payload, "target_servers") || []),
      # The controller now constructs proper target maps from Server
      # records. Atomize the fusebox_node string we got over JSON.
      targets: parse_targets(get(payload, "targets")),
      network_id: get(payload, "network_id"),
      cluster_bridge_name: nil,
      release_cookie: get(payload, "release_cookie"),
      project_type: parse_project_type(get(payload, "project_type")),
      backend_release_name: get(payload, "backend_release_name"),
      workspace_image_variant: get(payload, "workspace_image_variant"),
      source_ref: get(payload, "source_ref"),
      build_queue_id: get(payload, "build_queue_id"),
      # B-4874: a release build names its tag and the installation's
      # allowed signers; the pipeline refuses to build an unverified tag.
      verify_tag: get(payload, "verify_tag"),
      allowed_signers: get(payload, "allowed_signers"),
      # `deploy_mode` controls which Fusebox.DeployOrchestrator path
      # runs after build (bare_metal vs hot vs cold). BuildTracker.parse_deploy_mode
      # falls back to :cold if absent — so for fusebox / other bare-metal
      # services this MUST come through, otherwise self-deploy is bypassed.
      deploy_mode: get(payload, "deploy_mode"),
      # B-4732: framework profile (absent on pre-profile claim payloads)
      stack: parse_stack(get(payload, "stack")),
      config: get(payload, "config") || %{}
    }
  end

  defp parse_stack(stack)
       when stack in [
              "phoenix",
              "otp",
              "laravel",
              "php_plain",
              "nextjs",
              "flask",
              "static",
              "custom"
            ] do
    String.to_existing_atom(stack)
  end

  defp parse_stack(stack) when is_atom(stack) and not is_nil(stack), do: stack
  defp parse_stack(_), do: :phoenix

  defp parse_targets(nil), do: nil
  defp parse_targets([]), do: nil

  defp parse_targets(list) when is_list(list) do
    Enum.map(list, fn t ->
      %{
        server_name: get(t, "server_name"),
        fusebox_node: get(t, "fusebox_node") |> to_atom_safe(),
        wireguard_ip: get(t, "wireguard_ip")
      }
    end)
  end

  # Node names arrive in the trusted control-plane claim payload; the
  # set of possible node atoms is bounded by the fleet's host list.
  # (Allowlisted in config/quality_allowlist.txt, B-4751.)
  defp to_atom_safe(nil), do: nil
  defp to_atom_safe(a) when is_atom(a), do: a
  defp to_atom_safe(s) when is_binary(s), do: String.to_atom(s)

  defp get(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, existing_atom(key))
  end

  # Keys here are code literals ("server_name", ...); to_existing_atom
  # either returns the already-interned literal or nil — never mints.
  defp existing_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end

  defp build_version do
    Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S")
  end

  defp parse_project_type(nil), do: :standard
  defp parse_project_type("standard"), do: :standard
  defp parse_project_type("umbrella"), do: :umbrella
  defp parse_project_type(atom) when is_atom(atom), do: atom
  defp parse_project_type(_), do: :standard

  # B-057: capture dep manifest after a successful build and post it to OpsCenter.
  # Runs only when BUILD_AGENT_DEPS_AUDIT=true. Never raises — failure is a warning.
  defp maybe_post_dep_manifest(build, queue_id) do
    case BuildAgent.DepManifest.capture(build) do
      nil ->
        :ok

      manifest ->
        # B-1071: send `project_slug`, not `project_id`.
        #
        # This line was `build[:project_id]`. `build` is a %BuildTracker{} struct,
        # which does not implement Access, so it raised
        # `BuildAgent.BuildTracker.fetch/2 is undefined` and the rescue below
        # turned it into a warning — the POST never happened. And the struct has
        # no `project_id` field at all, so even as a plain map it would have sent
        # nil, which OpsCenter rejects as `invalid_manifest`.
        #
        # Nobody noticed because capture is gated on BUILD_AGENT_DEPS_AUDIT and
        # that was never set. The feature was dark, and being dark is what let a
        # never-working code path look finished.
        #
        # `project_slug` IS on the struct and is what the agent builds out of
        # (/build/<slug>); OpsCenter resolves it to the id.
        manifest_with_project =
          Map.put(manifest, "project_slug", build.project_slug)

        OpsCenterClient.post_dependency_manifest(queue_id, manifest_with_project)
    end
  rescue
    err ->
      Logger.warning("QueuePoller: dep manifest post failed: #{Exception.message(err)}")
      :ok
  end
end
