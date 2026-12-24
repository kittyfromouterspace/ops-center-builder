defmodule BuildAgent.CronFilePipelineTest do
  @moduledoc """
  B-43: the build reads `.opscenter/cron.yml` right after the checkout, fails
  on an invalid file, and ships the normalised file with the artifact.
  """
  use ExUnit.Case, async: false

  alias BuildAgent.BuildPipeline
  alias BuildAgent.BuildTracker
  alias BuildAgent.OpsCenterClient

  setup do
    dir = Path.join(System.tmp_dir!(), "cron-pipe-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, build} =
      BuildTracker.create_build(%{
        project_slug: "example_app",
        branch: "main",
        version: "v",
        repo_url: "r",
        deployment_id: "d",
        secrets: %{}
      })

    %{dir: dir, build: build}
  end

  test "the cron_file step runs right after the checkout, before the app's own code" do
    steps = BuildPipeline.build_steps()
    assert Enum.take(steps, 2) == ["clone", "cron_file"]
  end

  test "no file: the build carries cron_file nil", %{dir: dir, build: build} do
    assert {:ok, %{cron_file: nil}} = BuildPipeline.cron_file_step(build, dir)
    assert {:ok, %{cron_file: nil}} = BuildTracker.get_build(build.id)
  end

  test "a valid file is normalised onto the build", %{dir: dir, build: build} do
    File.mkdir_p!(Path.join(dir, ".opscenter"))

    File.write!(Path.join(dir, ".opscenter/cron.yml"), """
    jobs:
      - name: cleanup
        schedule: "*/10 * * * *"
        http: { path: /api/cron/cleanup }
    """)

    assert {:ok, %{cron_file: %{"jobs" => [%{"name" => "cleanup"}]}}} =
             BuildPipeline.cron_file_step(build, dir)

    assert {:ok, %{cron_file: %{"jobs" => [_]}}} = BuildTracker.get_build(build.id)
  end

  test "an invalid file fails the step with the reason", %{dir: dir, build: build} do
    File.mkdir_p!(Path.join(dir, ".opscenter"))
    File.write!(Path.join(dir, ".opscenter/cron.yml"), "jobs: nope\n")
    assert {:error, msg} = BuildPipeline.cron_file_step(build, dir)
    assert msg =~ ".opscenter/cron.yml"
  end

  test "the registration metadata always carries the build's cron file", %{build: build} do
    assert BuildPipeline.artifact_metadata(%{build | cron_file: nil}) == %{cron_file: nil}
    file = %{"version" => 1, "jobs" => []}
    assert BuildPipeline.artifact_metadata(%{build | cron_file: file}) == %{cron_file: file}
  end

  describe "registration" do
    setup do
      bypass = Bypass.open()

      prev =
        for k <- [:ops_center_url, :internal_api_token, :retry_delays_ms],
            do: {k, Application.get_env(:build_agent, k)}

      Application.put_env(:build_agent, :ops_center_url, "http://localhost:#{bypass.port}")
      Application.put_env(:build_agent, :internal_api_token, "t")
      Application.put_env(:build_agent, :retry_delays_ms, [])

      on_exit(fn ->
        for {k, v} <- prev,
            do:
              if(v == nil,
                do: Application.delete_env(:build_agent, k),
                else: Application.put_env(:build_agent, k, v)
              )
      end)

      %{bypass: bypass}
    end

    defp expect_body(bypass) do
      test_pid = self()

      Bypass.expect_once(bypass, "POST", "/api/internal/artifacts", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:body, Jason.decode!(raw)})
        Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok"}))
      end)
    end

    test "the HTTP registration body carries the cron file", %{bypass: bypass} do
      expect_body(bypass)
      file = %{"version" => 1, "jobs" => [%{"name" => "cleanup"}]}

      OpsCenterClient.register(%{
        project_slug: "example_app",
        artifact_hash: "abc",
        cron_file: file
      })

      assert_receive {:body, %{"cron_file" => ^file}}
    end

    test "a build without a file sends cron_file null, so core knows the build reported", %{
      bypass: bypass
    } do
      expect_body(bypass)

      OpsCenterClient.register(%{
        project_slug: "example_app",
        artifact_hash: "abc",
        cron_file: nil
      })

      assert_receive {:body, body}
      assert Map.has_key?(body, "cron_file")
      assert body["cron_file"] == nil
    end

    test "attrs without the key (an older caller) send no cron_file", %{bypass: bypass} do
      expect_body(bypass)
      OpsCenterClient.register(%{project_slug: "example_app", artifact_hash: "abc"})
      assert_receive {:body, body}
      refute Map.has_key?(body, "cron_file")
    end
  end
end
