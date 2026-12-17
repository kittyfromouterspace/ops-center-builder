defmodule BuildAgentTest do
  use ExUnit.Case, async: true

  # The build_agent is a pull-mode worker with no HTTP surface. The vestigial
  # loopback Bandit/Router (a /health nothing reached + 410'd /builds stubs)
  # was removed in B-135 — it sat ahead of the QueuePoller in the supervision
  # tree, so a stall starting it could silently stop claiming while the ops_center
  # heartbeat still reported :ok (the 2026-06-09 claim wedge).

  test "no HTTP listener: BuildAgent.Router was removed (B-135)" do
    refute Code.ensure_loaded?(BuildAgent.Router)
  end

  test "the worker supervision tree is running with the build tracker" do
    assert is_pid(Process.whereis(BuildAgent.Supervisor))

    child_ids =
      BuildAgent.Supervisor
      |> Supervisor.which_children()
      |> Enum.map(fn {id, _pid, _type, _mods} -> id end)

    assert BuildAgent.BuildTracker in child_ids
    # No Bandit/HTTP listener among the supervised children.
    refute Enum.any?(child_ids, fn id -> id == Bandit or id == {:bandit, Bandit} end)
  end
end
