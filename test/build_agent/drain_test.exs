defmodule BuildAgent.DrainTest do
  # async: false — BuildTracker + QueuePoller are global named GenServers.
  use ExUnit.Case, async: false

  alias BuildAgent.{BuildTracker, Drain}

  @live [:pending, :building, :deploying]

  setup do
    # Clean slate: drive any pre-existing live builds to a terminal status so
    # idle?/0 reflects only what this test creates (BuildTracker never removes
    # rows).
    for b <- BuildTracker.list_builds(), b.status in @live do
      BuildTracker.update_build(b.id, %{status: :completed})
    end

    :ok
  end

  defp create(slug) do
    {:ok, build} =
      BuildTracker.create_build(%{
        project_slug: slug,
        branch: "main",
        version: "v",
        repo_url: "r",
        deployment_id: "d",
        secrets: %{}
      })

    build
  end

  test "idle? is true when no build is in a live status" do
    assert Drain.idle?() == true
  end

  test "idle? is false while a build is claimed/running, true once terminal" do
    build = create("proj-a")
    assert Drain.idle?() == false

    {:ok, _} = BuildTracker.update_build(build.id, %{status: :completed})
    assert Drain.idle?() == true
  end

  test "each live status blocks reap; failed/completed do not" do
    build = create("proj-b")

    for status <- @live do
      {:ok, _} = BuildTracker.update_build(build.id, %{status: status})
      assert Drain.idle?() == false, "expected NOT idle while build is #{status}"
    end

    for status <- [:completed, :failed] do
      {:ok, _} = BuildTracker.update_build(build.id, %{status: status})
      assert Drain.idle?() == true, "expected idle once build is #{status}"
    end
  end

  test "on_drain/on_resume are safe no-throw drain hooks" do
    assert :ok = Drain.on_drain()
    assert :ok = Drain.on_resume()
  end
end
