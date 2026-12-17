defmodule BuildAgent.QueuePollerIdleOnlyTest do
  @moduledoc """
  Tripwire for ops_center B-926.

  `OpsCenter.ControlPlane.BuildClaim.claim_next/1` re-offers, unconditionally,
  any `:building` row already `claimed_by` the polling worker. That closes the
  hole where a lost claim ACK stranded a build for 90 minutes (the queue row is
  `:building` server-side, the agent never learned it, and the row both fails
  the `status = 'queued'` filter and blocks its own project) — but it is only
  safe because of a property of THIS module:

      the poller has a single in-flight slot and does not claim while it is
      occupied, so a poll is an assertion of idleness.

  Given that, an idle agent that owns a `:building` row is itself the evidence
  that its claim ACK was lost, and re-offering is correct. If the poller ever
  gains a second slot, or starts polling mid-build (e.g. to carry progress),
  the server-side re-offer would hand a worker a build it is already running.
  These tests fail loudly if that property is removed, and the fix is then to
  make the re-offer conditional — the poll must carry the agent's current
  build id so the server can tell "I have this" from "I lost this".

  Do not delete these without reading `OpsCenter.ControlPlane.BuildClaim`.
  """

  # async: false — mutates global :build_agent app config, uses Bypass.
  use ExUnit.Case, async: false

  alias BuildAgent.QueuePoller

  @token "test-internal-token"

  setup do
    bypass = Bypass.open()

    prev_url = Application.get_env(:build_agent, :ops_center_url)
    prev_tok = Application.get_env(:build_agent, :internal_api_token)

    Application.put_env(:build_agent, :ops_center_url, "http://localhost:#{bypass.port}")
    Application.put_env(:build_agent, :internal_api_token, @token)

    on_exit(fn ->
      restore(:ops_center_url, prev_url)
      restore(:internal_api_token, prev_tok)
    end)

    test_pid = self()

    Bypass.stub(bypass, "POST", "/api/internal/build-queue/claim", fn conn ->
      send(test_pid, :claim_attempted)
      Plug.Conn.resp(conn, 204, "")
    end)

    %{bypass: bypass}
  end

  describe "a poll is an assertion of idleness (ops_center B-926)" do
    test "no claim is issued while the in-flight build task is alive" do
      busy = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(busy, :kill) end)

      state = state(in_flight: busy)

      assert {:noreply, ^state} = QueuePoller.handle_info(:tick, state)

      refute_receive :claim_attempted, 300
    end

    test "a claim IS issued when the poller is idle" do
      state = state(in_flight: nil)

      assert {:noreply, %{in_flight: nil}} = QueuePoller.handle_info(:tick, state)

      assert_receive :claim_attempted, 2_000
    end

    test "the tick that observes a finished build clears the slot without claiming" do
      done = spawn(fn -> :ok end)
      # Let it exit so Process.alive?/1 is false by the time the tick runs.
      ref = Process.monitor(done)
      assert_receive {:DOWN, ^ref, :process, ^done, _}, 1_000

      assert {:noreply, %{in_flight: nil}} =
               QueuePoller.handle_info(:tick, state(in_flight: done))

      refute_receive :claim_attempted, 300
    end

    test "no claim is issued while drained (B-387 self-drain)" do
      state = state(in_flight: nil, paused: true)

      assert {:noreply, ^state} = QueuePoller.handle_info(:tick, state)

      refute_receive :claim_attempted, 300
    end
  end

  # Long interval so the `Process.send_after(self(), :tick, …)` that every tick
  # arms cannot fire during the test and re-enter the poller behind our back.
  defp state(overrides) do
    %{interval: 60_000, enabled: true, paused: false, in_flight: nil}
    |> Map.merge(Map.new(overrides))
  end

  defp restore(key, nil), do: Application.delete_env(:build_agent, key)
  defp restore(key, prev), do: Application.put_env(:build_agent, key, prev)
end
