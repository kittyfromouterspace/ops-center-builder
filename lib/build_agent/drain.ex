defmodule BuildAgent.Drain do
  @moduledoc """
  Self-drain callbacks for `ops_center_runtime` (B-386 / ops_center B-387).

  When this build_agent VM is the OUTGOING replica of a swap (the in-VM
  `OpsCenter.Runtime.HeartbeatSender` sees the reflected `desired_version` differ from
  its own artifact hash), the reconciler running the project as
  `rollout_strategy: :drain_when_idle` holds `:swap_reap_old` until this VM
  reports `drain_safe`. That lets an in-flight build finish instead of being
  killed mid-compile by the swap.

  build_agent is pull-mode (no Oban): "busy" means a build is currently
  claimed/running (a `BuildAgent.BuildTracker` row in a live status), and the
  work intake we pause on drain is `BuildAgent.QueuePoller` claiming NEW builds.

  Wired via `config :ops_center_runtime, :drain` (see `config/config.exs`). The
  HeartbeatSender only emits `drain_safe` while draining; the rest of the time
  these callbacks aren't consulted.

  Follows the runtime's drain contract, including the fail-safe: if `idle?/0` cannot
  determine state it returns `false` (NOT idle), so a build_agent that can't
  introspect itself is never reaped mid-build (the reconciler's max-drain
  timeout is the backstop).
  """

  require Logger

  # A build occupying one of these statuses is live work we must not interrupt.
  # Completed/failed rows linger in the tracker map (never removed) and do NOT
  # count as busy.
  @live_statuses [:pending, :building, :deploying]

  @doc """
  Feeds `drain_safe`: true when no build is in flight, so the outgoing VM may be
  reaped. False while a build is claimed/running, or on any error (fail-safe:
  don't reap a possibly-mid-build VM).
  """
  @spec idle?() :: boolean()
  def idle? do
    not Enum.any?(BuildAgent.BuildTracker.list_builds(), fn build ->
      build.status in @live_statuses
    end)
  rescue
    e ->
      Logger.warning("BuildAgent.Drain.idle?: #{Exception.message(e)} — reporting NOT idle")
      false
  end

  @doc """
  Called when this VM begins draining: stop claiming NEW builds so the poller
  can quiesce to idle (the in-flight build, if any, still runs to completion).
  Without this an outgoing VM under continuous build load never goes idle and is
  held until the max-drain timeout.
  """
  @spec on_drain() :: :ok
  def on_drain do
    BuildAgent.QueuePoller.pause()
    Logger.info("BuildAgent.Drain: paused build claiming (draining)")
    :ok
  rescue
    e ->
      Logger.warning("BuildAgent.Drain.on_drain: #{Exception.message(e)}")
      :ok
  end

  @doc """
  Called if draining is cancelled (desired_version reverts to this VM's hash
  before reap). Resume claiming builds.
  """
  @spec on_resume() :: :ok
  def on_resume do
    BuildAgent.QueuePoller.resume()
    Logger.info("BuildAgent.Drain: resumed build claiming (drain cancelled)")
    :ok
  rescue
    e ->
      Logger.warning("BuildAgent.Drain.on_resume: #{Exception.message(e)}")
      :ok
  end
end
