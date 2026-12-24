defmodule BuildAgent.ArtifactRegistrationTest do
  use ExUnit.Case, async: false

  alias BuildAgent.ArtifactRegistration

  @token "test-internal-token"

  defmodule FakeControlPlaneClient do
    @moduledoc false
    # Test stub for `BuildAgent.FuseboxControlPlaneClient`. Each test
    # process drops a 3-arity fun into the process dictionary; this
    # stub reads it.

    def set_response(fun) when is_function(fun, 3) do
      Process.put(__MODULE__, fun)
    end

    def register_artifact(project_slug, source_path, opts) do
      case Process.get(__MODULE__) do
        nil -> {:error, :no_stub_response_set}
        fun -> fun.(project_slug, source_path, opts)
      end
    end
  end

  setup do
    bypass = Bypass.open()
    base_url = "http://localhost:#{bypass.port}"

    prev_url = Application.get_env(:build_agent, :ops_center_url)
    prev_tok = Application.get_env(:build_agent, :internal_api_token)
    prev_client = Application.get_env(:build_agent, :fusebox_control_plane_client)
    prev_delays = Application.get_env(:build_agent, :retry_delays_ms)

    Application.put_env(:build_agent, :ops_center_url, base_url)
    Application.put_env(:build_agent, :internal_api_token, @token)
    Application.put_env(:build_agent, :fusebox_control_plane_client, FakeControlPlaneClient)
    # Disable retry backoff under test — the production schedule is up
    # to ~77s per call and three sequential best-effort calls would
    # blow past ExUnit's 60s timeout.
    Application.put_env(:build_agent, :retry_delays_ms, [])

    artifact_root =
      Path.join(System.tmp_dir!(), "artifacts-#{System.unique_integer([:positive])}")

    File.mkdir_p!(artifact_root)

    on_exit(fn ->
      restore(:ops_center_url, prev_url)
      restore(:internal_api_token, prev_tok)
      restore(:fusebox_control_plane_client, prev_client)
      restore(:retry_delays_ms, prev_delays)
      File.rm_rf!(artifact_root)
    end)

    %{bypass: bypass, artifact_root: artifact_root}
  end

  # --- helpers ---

  defp tmp_source(content) do
    path = Path.join(System.tmp_dir!(), "src-#{System.unique_integer([:positive])}.ext4")
    File.write!(path, content)
    path
  end

  defp content_addressed_path(root, slug, hash) do
    Path.join([root, slug, "#{hash}.ext4"])
  end

  # The default stub mirrors Fusebox.ControlPlane.register_artifact: stream
  # sha256, copy to the canonical content-addressed path, return metadata.
  # Keeps observable semantics identical without needing a live Fusebox.
  defp local_register_stub(artifact_root) do
    fn project_slug, source_path, _opts ->
      if File.regular?(source_path) do
        bytes = File.read!(source_path)
        hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
        target = content_addressed_path(artifact_root, project_slug, hash)
        File.mkdir_p!(Path.dirname(target))

        unless File.exists?(target) do
          File.cp!(source_path, target)
        end

        {:ok,
         %{
           artifact_hash: hash,
           artifact_path: target,
           size_bytes: byte_size(bytes)
         }}
      else
        {:error, :source_not_found}
      end
    end
  end

  describe "register_successful_build/1" do
    test "drives RPC -> create -> present_on -> ready in order, with bearer auth", %{
      bypass: bypass,
      artifact_root: root
    } do
      src = tmp_source("fake-ext4-payload")
      content = File.read!(src)
      expected_hash = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
      expected_size = byte_size(content)

      {:ok, rpc_calls} = Agent.start_link(fn -> [] end)

      FakeControlPlaneClient.set_response(fn slug, path, opts ->
        Agent.update(rpc_calls, &[{slug, path, opts} | &1])
        local_register_stub(root).(slug, path, opts)
      end)

      {:ok, calls} = Agent.start_link(fn -> [] end)

      Bypass.expect(bypass, fn conn ->
        assert ["Bearer " <> tok] = Plug.Conn.get_req_header(conn, "authorization")
        assert tok == @token
        Agent.update(calls, &[{conn.method, conn.request_path} | &1])

        case {conn.method, conn.request_path} do
          {"POST", "/api/internal/artifacts"} ->
            {:ok, raw, conn} = Plug.Conn.read_body(conn)
            body = Jason.decode!(raw)
            assert body["artifact_hash"] == expected_hash
            assert body["size_bytes"] == expected_size
            Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok"}))

          {"POST", "/api/internal/artifacts/" <> rest} ->
            cond do
              String.ends_with?(rest, "/status") ->
                Plug.Conn.resp(
                  conn,
                  200,
                  Jason.encode!(%{status: "ok", artifact_status: "ready"})
                )

              String.ends_with?(rest, "/present_on") ->
                Plug.Conn.resp(
                  conn,
                  200,
                  Jason.encode!(%{status: "ok", present_on_servers: ["node-a"]})
                )

              true ->
                Plug.Conn.resp(conn, 404, Jason.encode!(%{error: "not_found"}))
            end
        end
      end)

      assert {:ok, hash} =
               ArtifactRegistration.register_successful_build(%{
                 project_slug: "demo_site",
                 source_path: src,
                 build_server_name: "node-a",
                 source_ref: "abc",
                 source_branch: "main"
               })

      assert hash == expected_hash

      assert [{slug, path, _opts}] = Agent.get(rpc_calls, & &1)
      assert slug == "demo_site"
      assert path == src

      ordered = calls |> Agent.get(& &1) |> Enum.reverse()

      assert [
               {"POST", "/api/internal/artifacts"},
               {"POST", "/api/internal/artifacts/" <> presence_rest},
               {"POST", "/api/internal/artifacts/" <> status_rest}
             ] = ordered

      assert String.ends_with?(presence_rest, "/present_on")
      assert String.starts_with?(presence_rest, expected_hash)
      assert String.ends_with?(status_rest, "/status")
      assert String.starts_with?(status_rest, expected_hash)

      assert File.exists?(content_addressed_path(root, "demo_site", expected_hash))

      File.rm!(src)
    end

    test "passes :fusebox_node through to the RPC client when set", %{
      bypass: bypass,
      artifact_root: root
    } do
      src = tmp_source("xyz")

      Bypass.expect(bypass, fn conn ->
        Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok"}))
      end)

      {:ok, captured} = Agent.start_link(fn -> nil end)

      FakeControlPlaneClient.set_response(fn slug, path, opts ->
        Agent.update(captured, fn _ -> opts end)
        local_register_stub(root).(slug, path, opts)
      end)

      assert {:ok, _hash} =
               ArtifactRegistration.register_successful_build(%{
                 project_slug: "demo_site",
                 source_path: src,
                 build_server_name: "node-a",
                 fusebox_node: :"fusebox@10.0.0.2"
               })

      assert Keyword.get(Agent.get(captured, & &1), :fusebox_node) == :"fusebox@10.0.0.2"

      File.rm!(src)
    end

    # B-43: the build's normalised .opscenter/cron.yml reaches the create call,
    # and "no file" (nil) is sent explicitly.
    test "carries cron_file to the create call, nil included", %{
      bypass: bypass,
      artifact_root: root
    } do
      test_pid = self()

      Bypass.expect(bypass, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)

        if conn.request_path == "/api/internal/artifacts",
          do: send(test_pid, {:create, Jason.decode!(raw)})

        Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok"}))
      end)

      FakeControlPlaneClient.set_response(local_register_stub(root))
      file = %{"version" => 1, "jobs" => [%{"name" => "cleanup"}]}

      for cron_file <- [file, nil] do
        src = tmp_source("cron-#{inspect(cron_file)}")

        assert {:ok, _} =
                 ArtifactRegistration.register_successful_build(%{
                   project_slug: "demo_site",
                   source_path: src,
                   build_server_name: "node-a",
                   cron_file: cron_file
                 })

        assert_receive {:create, body}
        assert Map.has_key?(body, "cron_file")
        assert body["cron_file"] == cron_file
      end
    end

    test "B-5263: the anonymisation rules reach the create call", %{
      bypass: bypass,
      artifact_root: root
    } do
      src = tmp_source("rules")
      rules = "version: 1\ntables:\n  sessions: truncate_table\n"
      test_pid = self()

      Bypass.expect(bypass, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)

        if conn.request_path == "/api/internal/artifacts" do
          send(test_pid, {:create_body, Jason.decode!(raw)})
        end

        Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok"}))
      end)

      FakeControlPlaneClient.set_response(local_register_stub(root))

      assert {:ok, _hash} =
               ArtifactRegistration.register_successful_build(%{
                 project_slug: "demo_site",
                 source_path: src,
                 build_server_name: "node-a",
                 anonymise_rules: rules
               })

      assert_received {:create_body, %{"anonymise_rules" => ^rules}}
      File.rm!(src)
    end

    test "additional_servers triggers extra present_on calls", %{
      bypass: bypass,
      artifact_root: root
    } do
      src = tmp_source("x")

      FakeControlPlaneClient.set_response(local_register_stub(root))

      {:ok, present_servers} = Agent.start_link(fn -> [] end)

      Bypass.expect(bypass, fn conn ->
        case {conn.method, conn.request_path} do
          {"POST", "/api/internal/artifacts"} ->
            Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok"}))

          {"POST", "/api/internal/artifacts/" <> rest} ->
            cond do
              String.ends_with?(rest, "/present_on") ->
                {:ok, raw, conn} = Plug.Conn.read_body(conn)
                body = Jason.decode!(raw)
                Agent.update(present_servers, &[body["server_name"] | &1])

                Plug.Conn.resp(
                  conn,
                  200,
                  Jason.encode!(%{status: "ok", present_on_servers: []})
                )

              String.ends_with?(rest, "/status") ->
                Plug.Conn.resp(
                  conn,
                  200,
                  Jason.encode!(%{status: "ok", artifact_status: "ready"})
                )

              true ->
                Plug.Conn.resp(conn, 404, "")
            end
        end
      end)

      assert {:ok, _hash} =
               ArtifactRegistration.register_successful_build(%{
                 project_slug: "demo_site",
                 source_path: src,
                 build_server_name: "node-a",
                 additional_servers: ["node-b"]
               })

      hits = present_servers |> Agent.get(& &1) |> Enum.reverse()
      assert "node-a" in hits
      assert "node-b" in hits

      File.rm!(src)
    end

    test "RPC failure: returns {:error, _} and does not call OpsCenter", %{bypass: bypass} do
      src = tmp_source("anything")

      FakeControlPlaneClient.set_response(fn _slug, _path, _opts ->
        {:error, :rpc_unreachable}
      end)

      # If OpsCenter is hit at all, this stub will flunk; Bypass.stub
      # (vs expect) lets the test pass when no request arrives.
      Bypass.stub(bypass, :any, :any, fn _conn ->
        flunk("OpsCenter was hit despite RPC failure")
      end)

      assert {:error, :rpc_unreachable} =
               ArtifactRegistration.register_successful_build(%{
                 project_slug: "demo_site",
                 source_path: src,
                 build_server_name: "node-a"
               })

      File.rm!(src)
    end

    test "RPC reports source_not_found: surfaces the error verbatim", %{bypass: _bypass} do
      FakeControlPlaneClient.set_response(fn _slug, _path, _opts ->
        {:error, :source_not_found}
      end)

      assert {:error, :source_not_found} =
               ArtifactRegistration.register_successful_build(%{
                 project_slug: "demo_site",
                 source_path: "/no/such/file.ext4",
                 build_server_name: "node-a"
               })
    end

    test "missing project_slug: graceful error without RPC", %{bypass: _bypass} do
      FakeControlPlaneClient.set_response(fn _slug, _path, _opts ->
        flunk("RPC must not be called when required keys are missing")
      end)

      assert {:error, {:missing, :project_slug}} =
               ArtifactRegistration.register_successful_build(%{
                 source_path: "/anything",
                 build_server_name: "node-a"
               })
    end

    test "OpsCenter API down: still returns {:ok, hash} (best-effort registration API)", %{
      bypass: bypass,
      artifact_root: root
    } do
      src = tmp_source("abc")
      FakeControlPlaneClient.set_response(local_register_stub(root))

      Bypass.down(bypass)

      assert {:ok, _hash} =
               ArtifactRegistration.register_successful_build(%{
                 project_slug: "demo_site",
                 source_path: src,
                 build_server_name: "node-a"
               })

      File.rm!(src)
    end
  end

  describe "register_failed_build/2" do
    test "POSTs status=failed for the given hash", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/internal/artifacts/h/status", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        assert body["status"] == "failed"
        Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok", artifact_status: "failed"}))
      end)

      assert {:ok, _} = ArtifactRegistration.register_failed_build("p", "h")
    end
  end

  defp restore(key, nil), do: Application.delete_env(:build_agent, key)
  defp restore(key, val), do: Application.put_env(:build_agent, key, val)
end
