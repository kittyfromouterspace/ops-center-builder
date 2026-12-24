defmodule BuildAgent.OpsCenterClient do
  @moduledoc """
  HTTP client for the OpsCenter internal artifact API.

  Implements the build-agent side of the content-addressed artifact
  contract introduced in Phase 2 of the declarative-reconciliation
  rewrite — see `docs/future-architecture.md` and the OpsCenter-side
  controller at `lib/ops_center_web/controllers/api/artifact_controller.ex`.

  The build agent stays decoupled from OpsCenter (no shared code, no
  Erlang RPC). All interaction is HTTP + bearer token.

  Config keys (`Application.get_env(:build_agent, …)`):
    * `:ops_center_url` — base URL, e.g. `https://ops.example.com` or the
      control plane's private-network address. Required: there is no default.
    * `:internal_api_token` — this worker's build-worker grant
      (`OPS_CENTER_BUILD_TOKEN`). The shared `INTERNAL_API_TOKEN` is not
      used: OpsCenter refuses it on build routes.

  Endpoints driven (all under `/api/internal/artifacts`):
    * `POST /`                    — `register/1`         (create or upsert row)
    * `POST /:hash/status`        — `mark_status/3`      (`:building` → `:ready`/`:failed`)
    * `POST /:hash/present_on`    — `mark_present_on/3`  (append server name)

  All functions are best-effort: HTTP errors are logged as warnings and
  return `:ok` so artifact registration **cannot break a build**. The
  reconciler observes the missing/stale row and converges later.
  """

  alias BuildAgent.HostDaemonClient

  require Logger

  @timeout 5_000

  @doc """
  Register (or upsert) a `BuildArtifact` row in OpsCenter.

  ## Required keys
    * `:project_slug` — string slug as known to OpsCenter.
    * `:artifact_hash` — sha256 hex of the `.ext4` file.

  ## Optional keys
    * `:source_ref` — git SHA the artifact was built from.
    * `:source_branch` — branch the build was triggered for.
    * `:size_bytes` — size of the `.ext4` on disk.
    * `:status` — one of `"pending"`, `"building"`, `"ready"`, `"failed"`,
      `"gc_eligible"` (defaults to `"building"` on the controller side).
    * `:present_on_servers` — list of server names already known to hold
      the file.
    * `:build_started_at` / `:build_finished_at` — ISO 8601 timestamps.
    * `:build_log_excerpt` — short tail of the build log.

  Returns `:ok` on success or any non-2xx status (still :ok — see
  module doc; this is best-effort by design).
  """
  # Artifact API calls retry on transport errors for the same reason
  # `mark_build_done` does: ops_center is often being swapped (by its own
  # self_deploy build, or by an unrelated VM swap) at the moment the build
  # agent reports completion, producing `:closed` / `:econnrefused`.
  # Without retries, the BuildArtifact row never lands; reconciler then
  # never sees a `:ready` artifact for the new SHA, never fires
  # PromoteIntentOnReadyArtifact, and `desired_version` never advances.
  # That manifests as "auto-deploy silently stopped working." All three
  # endpoints are idempotent OpsCenter-side, so retrying is safe.
  def register(attrs) when is_map(attrs) do
    case fetch_required(attrs, [:project_slug, :artifact_hash]) do
      :ok ->
        case BuildAgent.PgWriter.upsert_artifact(attrs) do
          :ok ->
            record_anonymise_rules(attrs)
            record_release_tag(attrs)
            record_cron_file(attrs)

          {:error, _reason} ->
            body = build_register_body(attrs)
            post_with_retry(opts_or_path(:create), body, "register")
        end

      {:error, missing} ->
        Logger.warning(
          "OpsCenterClient.register skipped: missing required keys: #{inspect(missing)}"
        )

        :ok
    end
  end

  @doc """
  Transition an artifact's status. `status` should be one of `:building`,
  `:ready`, `:failed`, `:gc_eligible`, `:pending` (atoms or equivalent
  strings accepted).
  """
  def mark_status(project_slug, artifact_hash, status)
      when is_binary(project_slug) and is_binary(artifact_hash) do
    case BuildAgent.PgWriter.update_artifact_status(project_slug, artifact_hash, status) do
      :ok ->
        :ok

      {:error, _reason} ->
        body = %{
          "project_slug" => project_slug,
          "status" => to_string(status)
        }

        post_with_retry(opts_or_path({:status, artifact_hash}), body, "mark_status")
    end
  end

  @doc """
  Append a server name to `present_on_servers` for the given hash. Idempotent.
  """
  def mark_present_on(project_slug, artifact_hash, server_name)
      when is_binary(project_slug) and is_binary(artifact_hash) and is_binary(server_name) do
    case BuildAgent.PgWriter.append_artifact_server(project_slug, artifact_hash, server_name) do
      :ok ->
        :ok

      {:error, _reason} ->
        body = %{
          "project_slug" => project_slug,
          "server_name" => server_name
        }

        post_with_retry(opts_or_path({:present_on, artifact_hash}), body, "mark_present_on")
    end
  end

  # --- Internals ---

  defp opts_or_path(:create), do: "/api/internal/artifacts"

  defp opts_or_path({:status, hash}),
    do: "/api/internal/artifacts/#{URI.encode_www_form(hash)}/status"

  defp opts_or_path({:present_on, hash}),
    do: "/api/internal/artifacts/#{URI.encode_www_form(hash)}/present_on"

  # ---- Build queue: pull-mode worker side ----

  @doc """
  Claim the oldest `:queued` `BuildQueue` row across all projects.

  Returns:
    * `{:ok, payload_map}` on a successful claim. Payload includes
      `build_queue_id`, `project_slug`, `source_ref`, `source_branch`,
      and the project config the build needs.
    * `:none` if there's nothing to build.
    * `:error` on any other failure (logged).
  """
  def claim_next_build(worker_node \\ to_string(node())) do
    url = base_url() <> "/api/internal/build-queue/claim"

    case headers() do
      {:error, :no_token} ->
        Logger.warning("OpsCenterClient.claim_next_build skipped: no OPS_CENTER_BUILD_TOKEN")
        :error

      {:ok, hdrs} ->
        do_claim(url, hdrs, %{worker_node: worker_node})
    end
  end

  defp do_claim(url, hdrs, body) do
    try do
      case Req.post(url,
             json: body,
             headers: hdrs,
             receive_timeout: @timeout,
             connect_options: [timeout: @timeout],
             retry: false
           ) do
        {:ok, %Req.Response{status: 204}} ->
          :none

        {:ok, %Req.Response{status: status, body: payload}} when status in 200..299 ->
          {:ok, decode_body(payload)}

        {:ok, %Req.Response{status: status}} ->
          Logger.warning("OpsCenterClient.claim_next_build non-2xx: HTTP #{status}")
          :error

        {:error, reason} ->
          Logger.warning("OpsCenterClient.claim_next_build transport error: #{inspect(reason)}")
          :error
      end
    rescue
      err ->
        Logger.warning("OpsCenterClient.claim_next_build crashed: #{Exception.message(err)}")
        :error
    end
  end

  @doc """
  Mark a `BuildQueue` row `:done` with the produced artifact hash.

  Retries on transport errors (the OpsCenter VM is often being swapped
  by *this very build* when the call lands, which produces `:closed`
  / `:econnrefused`). Without retries the queue row stays `:building`
  forever and blocks every future build of the same project. The
  OpsCenter endpoint is idempotent so re-posting is safe.
  """
  def mark_build_done(build_queue_id, artifact_hash) do
    case BuildAgent.PgWriter.mark_build_done(build_queue_id, artifact_hash) do
      :ok ->
        :ok

      {:error, _reason} ->
        post_with_retry(
          "/api/internal/build-queue/#{build_queue_id}/done",
          %{artifact_hash: artifact_hash},
          "build_queue.done"
        )
    end
  end

  @doc """
  B-057: post a dependency manifest for a completed build.

  Fire-and-forget: transport failures are logged as warnings and swallowed
  so the build outcome is never affected. Retries with the same backoff as
  other queue completion calls.
  """
  def post_dependency_manifest(build_queue_id, manifest) when is_map(manifest) do
    post_with_retry(
      "/api/internal/build-queue/#{build_queue_id}/dependency-manifest",
      Map.put(manifest, "build_queue_id", build_queue_id),
      "dependency_manifest"
    )
  end

  @doc """
  Best-effort live build step update for OpsCenter's pipeline view.
  """
  def post_build_step(build_queue_id, current_step, steps_completed \\ []) do
    post_with_retry(
      "/api/internal/build-queue/#{build_queue_id}/step",
      %{
        current_step: current_step,
        step_started_at: DateTime.utc_now(),
        steps_completed: steps_completed
      },
      "build_queue.step"
    )
  end

  @doc """
  Best-effort log tail append for OpsCenter's pipeline view.
  """
  def post_build_log(build_queue_id, lines) do
    post_with_retry(
      "/api/internal/build-queue/#{build_queue_id}/log",
      %{lines: List.wrap(lines)},
      "build_queue.log"
    )
  end

  @doc "Mark a `BuildQueue` row `:failed` with an error message."
  def mark_build_failed(build_queue_id, error_message) do
    case BuildAgent.PgWriter.mark_build_failed(build_queue_id, error_message) do
      :ok ->
        :ok

      {:error, _reason} ->
        post_with_retry(
          "/api/internal/build-queue/#{build_queue_id}/failed",
          %{error_message: error_message},
          "build_queue.failed"
        )
    end
  end

  # POST with exponential backoff for transport-layer failures only.
  # 200..299 short-circuits immediately; non-2xx is treated as terminal
  # because retrying a 4xx won't help. Used for every OpsCenter write
  # call: queue completion AND artifact registration. The OpsCenter VM
  # swap caused by an in-progress build is the typical source of the
  # `:closed` / `:econnrefused` failure; without retries the artifact
  # row never lands and PromoteIntentOnReadyArtifact never advances
  # `desired_version`, so auto-deploy silently breaks.
  @default_retry_delays_ms [1_000, 3_000, 8_000, 20_000, 45_000]

  defp retry_delays_ms do
    Application.get_env(:build_agent, :retry_delays_ms, @default_retry_delays_ms)
  end

  defp post_with_retry(path, body, label) do
    url = base_url() <> path

    case headers() do
      {:error, :no_token} ->
        Logger.warning("OpsCenterClient.#{label} skipped: no OPS_CENTER_BUILD_TOKEN configured")
        :ok

      {:ok, hdrs} ->
        do_post_with_retry(url, body, hdrs, label, retry_delays_ms(), 0)
    end
  end

  defp do_post_with_retry(url, body, hdrs, label, delays, attempt) do
    try do
      case Req.post(url,
             json: body,
             headers: hdrs,
             receive_timeout: @timeout,
             connect_options: [timeout: @timeout],
             retry: false
           ) do
        {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
          decoded = decode_body(resp_body)

          if attempt > 0 do
            Logger.info("OpsCenterClient.#{label} ok after #{attempt + 1} attempts")
          else
            Logger.debug("OpsCenterClient.#{label} ok: #{inspect(decoded)}")
          end

          {:ok, decoded}

        {:ok, %Req.Response{status: status, body: resp_body}} ->
          # 4xx/5xx — terminal. Retrying won't help (idempotency is
          # satisfied by the controller; if it returned non-2xx the row
          # is in some unexpected state).
          Logger.warning(
            "OpsCenterClient.#{label} non-2xx: HTTP #{status} — #{inspect(resp_body)} (attempt=#{attempt + 1}, not retrying)"
          )

          :ok

        {:error, reason} ->
          retry_or_give_up(url, body, hdrs, label, delays, attempt, reason)
      end
    rescue
      err ->
        retry_or_give_up(
          url,
          body,
          hdrs,
          label,
          delays,
          attempt,
          {:exception, Exception.message(err)}
        )
    end
  end

  defp retry_or_give_up(_url, _body, _hdrs, label, [], attempt, reason) do
    Logger.error(
      "OpsCenterClient.#{label} giving up after #{attempt + 1} attempts: #{inspect(reason)}"
    )

    :ok
  end

  defp retry_or_give_up(url, body, hdrs, label, [delay | rest], attempt, reason) do
    Logger.warning(
      "OpsCenterClient.#{label} transport error attempt=#{attempt + 1} reason=#{inspect(reason)} retrying_in_ms=#{delay}"
    )

    Process.sleep(delay)
    do_post_with_retry(url, body, hdrs, label, rest, attempt + 1)
  end

  # The OpsCenter API only ever returns JSON. If the upstream server forgot
  # to set `content-type: application/json` (some test harnesses skip it),
  # Req returns the raw string — best-effort decode here keeps callers
  # uniform.
  defp decode_body(body) when is_map(body), do: body

  defp decode_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _} -> body
    end
  end

  defp decode_body(other), do: other

  defp headers do
    case Application.get_env(:build_agent, :internal_api_token) do
      nil ->
        {:error, :no_token}

      "" ->
        {:error, :no_token}

      token when is_binary(token) ->
        {:ok,
         [
           {"authorization", "Bearer #{token}"},
           {"content-type", "application/json"}
         ]}
    end
  end

  # B-135: expose the resolved base URL for boot diagnostics (the QueuePoller
  # logs it so a stale/wrong ops_center URL is visible, not silent).
  @doc false
  def base_url_for_log, do: base_url()

  # B-1314: prefer a mesh-internal ops_center address over the configured one.
  #
  # The build agent reaches ops_center through its host's egress proxy (B-278),
  # so it arrives with a PUBLIC source IP. On 2026-08-30 an endpoint-level IP
  # guard in ops_center 404'd every such request: 784 consecutive
  # `claim_next_build non-2xx: HTTP 404`, a build queue nothing could drain, and
  # the fix for the outage stuck inside it. Recovery was hand-editing
  # /etc/app.env in the VM to point at an ops_center VM's fc-bridge IP — which
  # is exactly what this does automatically.
  #
  # Fusebox already knows a working address (its own local ops_center VM, or a
  # clustered peer's — `Fusebox.HeartbeatPump.any_ops_center_urls/1`, B-142 /
  # B-982 / B-1314). Ask it, cache the answer, and fall back to the configured
  # URL on any miss. Disable with `config :build_agent, :ops_center_direct_discovery, false`.
  defp base_url do
    (discovered_base_url() || configured_base_url()) |> String.trim_trailing("/")
  end

  defp configured_base_url do
    case Application.get_env(:build_agent, :ops_center_url) do
      url when is_binary(url) and url != "" ->
        url

      _ ->
        raise ArgumentError,
              "OPS_CENTER_URL is not configured and no control-plane address was discovered"
    end
  end

  @doc """
  Checks the transport a control-plane URL implies. The bearer token travels
  with every request, so plaintext `http` is only expected on loopback or a
  private network (the VM bridge or a VPN); anything else is flagged.
  """
  @spec transport_check(String.t() | nil) ::
          :ok | {:warn, String.t()} | {:error, :ops_center_url_not_configured}
  def transport_check(url) when url in [nil, ""], do: {:error, :ops_center_url_not_configured}

  def transport_check(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https"} ->
        :ok

      %URI{scheme: "http", host: host} when is_binary(host) ->
        if private_host?(host),
          do: :ok,
          else: {:warn, "control-plane URL #{url} sends the bearer token in plaintext"}

      _ ->
        {:warn, "control-plane URL #{url} is neither https nor private-network http"}
    end
  end

  defp private_host?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {10, _, _, _}} -> true
      {:ok, {172, b, _, _}} when b in 16..31 -> true
      {:ok, {192, 168, _, _}} -> true
      {:ok, {169, 254, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      {:ok, {a, _, _, _, _, _, _, _}} when a in 0xFC00..0xFDFF -> true
      _ -> false
    end
  end

  @discovery_cache :build_agent_ops_center_base
  @discovery_ttl_ms 60_000
  @discovery_rpc_timeout_ms 5_000
  @discovery_probe_timeout_ms 2_000

  # Never blocks a request. `HostDaemonClient.relay_rpc/5` reconnects with
  # `Process.sleep(1_000)` retries until its deadline, and base_url/0 is on
  # every call including the 5s QueuePoller tick — so a synchronous lookup
  # would stall the agent for seconds on each cache expiry. Instead: serve
  # whatever is cached (configured URL if nothing yet) and refresh out of band.
  defp discovered_base_url do
    if Application.get_env(:build_agent, :ops_center_direct_discovery, true) do
      case cached_discovery() do
        {:ok, url} ->
          url

        :miss ->
          spawn_refresh()
          nil
      end
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  # One refresh in flight at a time: the flag is claimed before spawning and
  # released by the task, so a burst of requests during a lookup produces one
  # RPC, not one per request.
  defp spawn_refresh do
    ensure_discovery_table()

    if :ets.insert_new(@discovery_cache, {:refreshing, true}) do
      Task.start(fn ->
        try do
          cache_discovery(discover_base_url())
        after
          :ets.delete(@discovery_cache, :refreshing)
        end
      end)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp discover_base_url do
    case HostDaemonClient.relay_rpc(
           [],
           Fusebox.HeartbeatPump,
           :any_ops_center_urls,
           [""],
           @discovery_rpc_timeout_ms
         ) do
      {:ok, urls} when is_list(urls) -> first_reachable(urls)
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  # The host agent reports where the control plane runs, not whether this VM can
  # get there: on a host that isolates its guests from each other, the direct
  # address never answers. Trusting it unchecked made every request time out
  # while the configured URL worked. Runs in the refresh task, never on the
  # request path.
  @doc false
  def first_reachable(urls) do
    url = Enum.find(urls, &(is_binary(&1) and reachable?(&1)))
    if url, do: Logger.debug("OpsCenterClient: using mesh-internal ops_center #{url} (B-1314)")
    url
  end

  # Any HTTP answer proves the path. No token is sent.
  defp reachable?(url) do
    match?(
      {:ok, %Req.Response{}},
      Req.get(String.trim_trailing(url, "/") <> "/health",
        receive_timeout: @discovery_probe_timeout_ms,
        connect_options: [timeout: @discovery_probe_timeout_ms],
        retry: false,
        redirect: false
      )
    )
  rescue
    _ -> false
  end

  # `nil` is cached too — a host whose fusebox cannot answer should not spawn a
  # refresh on every request; it retries once the TTL lapses.
  defp cached_discovery do
    with true <- :ets.whereis(@discovery_cache) != :undefined,
         [{:base, url, stamp}] <- :ets.lookup(@discovery_cache, :base),
         true <- System.monotonic_time(:millisecond) - stamp < @discovery_ttl_ms do
      {:ok, url}
    else
      _ -> :miss
    end
  end

  defp ensure_discovery_table do
    if :ets.whereis(@discovery_cache) == :undefined do
      :ets.new(@discovery_cache, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  rescue
    _ -> :ok
  end

  defp cache_discovery(url) do
    ensure_discovery_table()
    :ets.insert(@discovery_cache, {:base, url, System.monotonic_time(:millisecond)})
    :ok
  rescue
    _ -> :ok
  end

  # B-4874: kept out of the main upsert so an OpsCenter that has not added
  # the columns still registers every other build. Failing here leaves the
  # artifact without a signer, which OpsCenter treats as unverified: safe.
  defp record_release_tag(%{release_tag: tag, release_tag_signer: signer} = attrs)
       when is_binary(tag) and is_binary(signer) do
    case BuildAgent.PgWriter.record_release_tag(attrs) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "OpsCenterClient: release tag #{tag} not recorded on the artifact: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp record_release_tag(_attrs), do: :ok

  # B-43: separate statement, like the release tag, so an OpsCenter without
  # the column still registers the build.
  defp record_cron_file(%{cron_file: _} = attrs) do
    case BuildAgent.PgWriter.record_cron_file(attrs) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "OpsCenterClient: cron file not recorded on the artifact: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp record_cron_file(_attrs), do: :ok

  # B-5263: like the release tag, a separate update, so an OpsCenter without
  # the column still registers every build. Missing rules only mean the
  # coverage check says "no rules", which blocks a refresh: safe.
  defp record_anonymise_rules(%{anonymise_rules: rules} = attrs) when is_binary(rules) do
    case BuildAgent.PgWriter.record_anonymise_rules(attrs) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "OpsCenterClient: anonymisation rules not recorded on the artifact: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp record_anonymise_rules(_attrs), do: :ok

  defp build_register_body(attrs) do
    %{
      "project_slug" => fetch!(attrs, :project_slug),
      "artifact_hash" => fetch!(attrs, :artifact_hash)
    }
    |> maybe_put("artifact_kind", attrs[:artifact_kind] && to_string(attrs[:artifact_kind]))
    |> maybe_put("source_ref", attrs[:source_ref])
    |> maybe_put("source_branch", attrs[:source_branch])
    # B-738. maybe_put/3 drops nils, which is exactly right here: an absent
    # key leaves the column NULL = "range unknown". An empty changed_paths
    # list IS sent, because a known-empty range is a different fact.
    |> maybe_put("source_ref_from", attrs[:source_ref_from])
    |> maybe_put("commit_count", attrs[:commit_count])
    |> maybe_put("changed_paths", attrs[:changed_paths])
    |> maybe_put("tickets", attrs[:tickets])
    |> maybe_put("release_tag", attrs[:release_tag])
    |> maybe_put("release_tag_signer", attrs[:release_tag_signer])
    |> maybe_put("size_bytes", attrs[:size_bytes])
    |> maybe_put("status", attrs[:status] && to_string(attrs[:status]))
    |> maybe_put("present_on_servers", attrs[:present_on_servers])
    |> maybe_put("build_started_at", attrs[:build_started_at])
    |> maybe_put("build_finished_at", attrs[:build_finished_at])
    |> maybe_put("build_log_excerpt", attrs[:build_log_excerpt])
    # B-5263: the app's .opscenter/anonymise.yml at the built commit.
    |> maybe_put("anonymise_rules", attrs[:anonymise_rules])
    |> put_cron_file(attrs)
  end

  # B-43: a builder that read the checkout always sends the key, null when the
  # commit has no .opscenter/cron.yml, so OpsCenter can tell "no file" from an
  # older caller that never looked.
  defp put_cron_file(body, attrs) do
    if Map.has_key?(attrs, :cron_file),
      do: Map.put(body, "cron_file", attrs[:cron_file]),
      else: body
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp fetch!(attrs, key) do
    case Map.fetch(attrs, key) do
      {:ok, v} -> v
      :error -> raise KeyError, key: key, term: attrs
    end
  end

  defp fetch_required(attrs, keys) do
    missing =
      Enum.filter(keys, fn k ->
        case Map.get(attrs, k) do
          v when is_binary(v) and v != "" -> false
          _ -> true
        end
      end)

    case missing do
      [] -> :ok
      _ -> {:error, missing}
    end
  end
end
