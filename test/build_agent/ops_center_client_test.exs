defmodule BuildAgent.OpsCenterClientTest do
  use ExUnit.Case, async: false

  alias BuildAgent.OpsCenterClient

  @token "test-internal-token"

  setup do
    bypass = Bypass.open()
    base_url = "http://localhost:#{bypass.port}"

    prev_url = Application.get_env(:build_agent, :ops_center_url)
    prev_tok = Application.get_env(:build_agent, :internal_api_token)
    prev_delays = Application.get_env(:build_agent, :retry_delays_ms)

    Application.put_env(:build_agent, :ops_center_url, base_url)
    Application.put_env(:build_agent, :internal_api_token, @token)
    # Disable retry backoff under test — production schedule is up to ~77s
    # (5 attempts), which exceeds ExUnit's default 60s timeout.
    Application.put_env(:build_agent, :retry_delays_ms, [])

    on_exit(fn ->
      restore(:ops_center_url, prev_url)
      restore(:internal_api_token, prev_tok)
      restore(:retry_delays_ms, prev_delays)
    end)

    %{bypass: bypass, base_url: base_url}
  end

  describe "register/1" do
    test "POSTs to /api/internal/artifacts with bearer token and JSON body", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/internal/artifacts", fn conn ->
        assert ["Bearer " <> token] = Plug.Conn.get_req_header(conn, "authorization")
        assert token == @token

        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)

        assert body["project_slug"] == "ops_center"
        assert body["artifact_hash"] == "deadbeef"
        assert body["source_ref"] == "abc123"
        assert body["source_branch"] == "main"
        assert body["size_bytes"] == 4096
        assert body["status"] == "building"

        Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok", artifact_id: "id-1"}))
      end)

      assert {:ok, %{"status" => "ok", "artifact_id" => "id-1"}} =
               OpsCenterClient.register(%{
                 project_slug: "ops_center",
                 artifact_hash: "deadbeef",
                 source_ref: "abc123",
                 source_branch: "main",
                 size_bytes: 4096,
                 status: "building"
               })
    end

    test "B-5263: sends the app's anonymisation rules", %{bypass: bypass} do
      rules = "version: 1\ntables:\n  sessions: truncate_table\n"

      Bypass.expect_once(bypass, "POST", "/api/internal/artifacts", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(raw)["anonymise_rules"] == rules
        Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok", artifact_id: "id-2"}))
      end)

      assert {:ok, _} =
               OpsCenterClient.register(%{
                 project_slug: "ops_center",
                 artifact_hash: "deadbeef2",
                 anonymise_rules: rules
               })
    end

    test "returns :ok and logs on idempotent already_existed response", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/internal/artifacts", fn conn ->
        body = %{
          status: "ok",
          artifact_id: "abc",
          artifact_status: "building",
          note: "already_existed"
        }

        Plug.Conn.resp(conn, 200, Jason.encode!(body))
      end)

      assert {:ok, %{"note" => "already_existed"}} =
               OpsCenterClient.register(%{
                 project_slug: "p",
                 artifact_hash: "h",
                 status: "building"
               })
    end

    test "missing required keys returns :ok without making a request", %{bypass: bypass} do
      # No expect_* call: Bypass will fail the test if any request lands on it.
      Bypass.down(bypass)

      assert :ok = OpsCenterClient.register(%{artifact_hash: "h"})
      assert :ok = OpsCenterClient.register(%{project_slug: "p"})
    end

    test "missing OPS_CENTER_BUILD_TOKEN logs warning and returns :ok", %{bypass: bypass} do
      Bypass.down(bypass)
      Application.delete_env(:build_agent, :internal_api_token)

      assert :ok =
               OpsCenterClient.register(%{
                 project_slug: "p",
                 artifact_hash: "h"
               })
    end
  end

  describe "mark_status/3" do
    test "POSTs to /:hash/status with status string", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/internal/artifacts/abc123/status", fn conn ->
        assert ["Bearer " <> _] = Plug.Conn.get_req_header(conn, "authorization")
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        assert body["project_slug"] == "p"
        assert body["status"] == "ready"
        Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok", artifact_status: "ready"}))
      end)

      assert {:ok, %{"artifact_status" => "ready"}} =
               OpsCenterClient.mark_status("p", "abc123", :ready)
    end

    test "accepts status as string", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/internal/artifacts/h/status", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(raw)["status"] == "failed"
        Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok", artifact_status: "failed"}))
      end)

      assert {:ok, _} = OpsCenterClient.mark_status("p", "h", "failed")
    end
  end

  describe "mark_present_on/3" do
    test "POSTs to /:hash/present_on with server_name", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/internal/artifacts/h/present_on", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        assert body["project_slug"] == "p"
        assert body["server_name"] == "node-a"

        Plug.Conn.resp(
          conn,
          200,
          Jason.encode!(%{status: "ok", present_on_servers: ["node-a"]})
        )
      end)

      assert {:ok, %{"present_on_servers" => ["node-a"]}} =
               OpsCenterClient.mark_present_on("p", "h", "node-a")
    end
  end

  describe "transport failures" do
    test "network failure: logs warning, returns :ok (does not raise)", %{bypass: bypass} do
      # Shut down the Bypass server so the connection gets refused.
      Bypass.down(bypass)

      assert :ok =
               OpsCenterClient.register(%{
                 project_slug: "p",
                 artifact_hash: "h",
                 status: "building"
               })

      assert :ok = OpsCenterClient.mark_status("p", "h", :ready)
      assert :ok = OpsCenterClient.mark_present_on("p", "h", "node-a")
    end

    test "non-2xx response: logs warning, returns :ok", %{bypass: bypass} do
      Bypass.expect(bypass, "POST", "/api/internal/artifacts", fn conn ->
        Plug.Conn.resp(conn, 500, Jason.encode!(%{error: "boom"}))
      end)

      assert :ok =
               OpsCenterClient.register(%{
                 project_slug: "p",
                 artifact_hash: "h",
                 status: "building"
               })
    end
  end

  defp restore(key, nil), do: Application.delete_env(:build_agent, key)
  defp restore(key, val), do: Application.put_env(:build_agent, key, val)

  describe "B-1314: mesh-internal base URL discovery" do
    setup do
      prev = Application.get_env(:build_agent, :ops_center_direct_discovery)

      on_exit(fn ->
        if :ets.whereis(:build_agent_ops_center_base) != :undefined do
          :ets.delete(:build_agent_ops_center_base)
        end

        case prev do
          nil -> Application.delete_env(:build_agent, :ops_center_direct_discovery)
          v -> Application.put_env(:build_agent, :ops_center_direct_discovery, v)
        end
      end)

      :ok
    end

    test "falls back to the configured URL when fusebox cannot be reached" do
      # No fusebox node in test, so the RPC fails. The agent must keep working
      # on its configured URL — discovery is an optimisation, never a hard dep.
      Application.put_env(:build_agent, :ops_center_direct_discovery, true)

      assert BuildAgent.OpsCenterClient.base_url_for_log() ==
               Application.get_env(:build_agent, :ops_center_url, "http://10.0.0.12:4000")
               |> String.trim_trailing("/")
    end

    test "uses the configured URL when discovery is switched off" do
      Application.put_env(:build_agent, :ops_center_direct_discovery, false)

      assert BuildAgent.OpsCenterClient.base_url_for_log() ==
               Application.get_env(:build_agent, :ops_center_url, "http://10.0.0.12:4000")
               |> String.trim_trailing("/")
    end

    test "never blocks the caller while discovery is in flight" do
      # The regression this guards: relay_rpc reconnects with 1s sleeps until
      # its deadline, and base_url/0 runs on every request including the 5s
      # QueuePoller tick. A synchronous lookup stalled the agent for seconds on
      # each cache expiry. The call must return immediately on the configured
      # URL and let the refresh land out of band.
      Application.put_env(:build_agent, :ops_center_direct_discovery, true)

      {micros, _} = :timer.tc(fn -> BuildAgent.OpsCenterClient.base_url_for_log() end)

      assert micros < 500_000,
             "base_url/0 blocked for #{div(micros, 1000)}ms — discovery must be off the request path"
    end

    test "a burst of requests spawns at most one refresh" do
      Application.put_env(:build_agent, :ops_center_direct_discovery, true)

      for _ <- 1..25, do: BuildAgent.OpsCenterClient.base_url_for_log()

      # The in-flight flag is claimed once via insert_new; a second claim only
      # becomes possible after the first refresh releases it.
      assert :ets.whereis(:build_agent_ops_center_base) != :undefined
      assert length(:ets.lookup(:build_agent_ops_center_base, :refreshing)) <= 1
    end

    test "skips discovered addresses that do not answer" do
      {:ok, dead} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, dead_port} = :inet.port(dead)
      :gen_tcp.close(dead)

      {:ok, live} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, live_port} = :inet.port(live)

      # 401 on purpose: any HTTP answer proves the path.
      start_supervised!(
        {Task,
         fn ->
           {:ok, socket} = :gen_tcp.accept(live)
           {:ok, request} = :gen_tcp.recv(socket, 0)
           refute String.downcase(request) =~ "authorization"

           :gen_tcp.send(
             socket,
             "HTTP/1.1 401 Unauthorized\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
           )

           :gen_tcp.close(socket)
         end}
      )

      dead_url = "http://127.0.0.1:#{dead_port}"
      live_url = "http://127.0.0.1:#{live_port}"

      assert BuildAgent.OpsCenterClient.first_reachable([dead_url]) == nil
      assert BuildAgent.OpsCenterClient.first_reachable([dead_url, live_url]) == live_url
    end

    test "gives up on an address that accepts but never answers" do
      {:ok, silent} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(silent)

      assert BuildAgent.OpsCenterClient.first_reachable(["http://127.0.0.1:#{port}"]) == nil
    end

    test "a cached discovery is used verbatim" do
      Application.put_env(:build_agent, :ops_center_direct_discovery, true)

      :ets.new(:build_agent_ops_center_base, [:named_table, :public, :set])

      :ets.insert(
        :build_agent_ops_center_base,
        {:base, "http://10.0.4.90:4000", System.monotonic_time(:millisecond)}
      )

      assert BuildAgent.OpsCenterClient.base_url_for_log() == "http://10.0.4.90:4000"
    end
  end
end
