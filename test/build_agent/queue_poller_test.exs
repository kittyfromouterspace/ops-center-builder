defmodule BuildAgent.QueuePollerTest do
  # async: false — mutates global :build_agent app config, uses Bypass.
  use ExUnit.Case, async: false

  alias BuildAgent.OpsCenterClient

  @token "test-internal-token"

  setup do
    bypass = Bypass.open()
    base_url = "http://localhost:#{bypass.port}"

    prev_url = Application.get_env(:build_agent, :ops_center_url)
    prev_tok = Application.get_env(:build_agent, :internal_api_token)

    Application.put_env(:build_agent, :ops_center_url, base_url)
    Application.put_env(:build_agent, :internal_api_token, @token)

    on_exit(fn ->
      restore(:ops_center_url, prev_url)
      restore(:internal_api_token, prev_tok)
    end)

    %{bypass: bypass}
  end

  describe "claim_next_build/1" do
    test "returns :none when OpsCenter answers 204", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/internal/build-queue/claim", fn conn ->
        Plug.Conn.resp(conn, 204, "")
      end)

      assert :none = OpsCenterClient.claim_next_build("test@host")
    end

    test "returns {:ok, payload} on a successful claim", %{bypass: bypass} do
      payload = %{
        "build_queue_id" => "abc",
        "project_slug" => "ops_center",
        "source_ref" => "deadbeef",
        "source_branch" => "main",
        "target_servers" => ["node-a"]
      }

      Bypass.expect_once(bypass, "POST", "/api/internal/build-queue/claim", fn conn ->
        assert ["Bearer " <> token] = Plug.Conn.get_req_header(conn, "authorization")
        assert token == @token

        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        assert body["worker_node"] == "test@host"

        Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(payload))
      end)

      assert {:ok, ^payload} = OpsCenterClient.claim_next_build("test@host")
    end

    test "returns :error on transport failure", %{bypass: bypass} do
      Bypass.down(bypass)
      assert :error = OpsCenterClient.claim_next_build("test@host")
    end
  end

  describe "mark_build_done/2" do
    test "POSTs artifact_hash to /:id/done", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/internal/build-queue/q-1/done", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        assert body["artifact_hash"] == "ART"

        Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{status: "ok"}))
      end)

      assert {:ok, %{"status" => "ok"}} = OpsCenterClient.mark_build_done("q-1", "ART")
    end
  end

  describe "mark_build_failed/2" do
    test "POSTs error_message to /:id/failed", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/internal/build-queue/q-2/failed", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        assert body["error_message"] == "boom"

        Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{status: "ok"}))
      end)

      assert {:ok, %{"status" => "ok"}} = OpsCenterClient.mark_build_failed("q-2", "boom")
    end
  end

  describe "live build progress" do
    test "POSTs current step updates", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/internal/build-queue/q-3/step", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        assert body["current_step"] == "compile"
        assert [%{"step" => "deps"}] = body["steps_completed"]
        assert is_binary(body["step_started_at"])

        Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{status: "ok"}))
      end)

      assert {:ok, %{"status" => "ok"}} =
               OpsCenterClient.post_build_step("q-3", "compile", [%{"step" => "deps"}])
    end

    test "POSTs log tail lines", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/internal/build-queue/q-4/log", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        assert body["lines"] == ["one", "two"]

        Plug.Conn.put_resp_header(conn, "content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{status: "ok"}))
      end)

      assert {:ok, %{"status" => "ok"}} = OpsCenterClient.post_build_log("q-4", ["one", "two"])
    end
  end

  defp restore(key, nil), do: Application.delete_env(:build_agent, key)
  defp restore(key, prev), do: Application.put_env(:build_agent, key, prev)
end
