import Config

# B-387 self-drain: report `drain_safe` to ops_center so a swap under
# `rollout_strategy: :drain_when_idle` waits for an in-flight build to finish
# instead of killing it mid-compile. `idle?` gates drain_safe; `on_drain` stops
# claiming new builds while draining so the outgoing VM quiesces. Function
# captures are resolved at call time (release-safe). See `BuildAgent.Drain`.
config :ops_center_runtime, :drain,
  idle?: &BuildAgent.Drain.idle?/0,
  on_drain: &BuildAgent.Drain.on_drain/0,
  on_resume: &BuildAgent.Drain.on_resume/0

# Test-only override: tests start their own QueuePoller instances or skip
# polling entirely; don't auto-start the global one.
if config_env() == :test do
  config :build_agent, :start_queue_poller, false
end

# B-135: capture OTP/SASL supervisor + crash reports as log events so a child
# that crashes or hangs at boot is visible (not just an opaque "app halted").
config :logger, level: :info

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Handlers (added by Logger.add_handlers/1 in BuildAgent.Application):
#  - syslog: UDP to the host bridge for VictoriaLogs ingestion.
#  - file: B-135 — a DURABLE on-disk log. During the 2026-06-09 wedge the
#    syslog->VictoriaLogs path returned nothing, the daemon emits no console
#    output, and there was no crash dump, so the builder was completely
#    un-diagnosable. This writes every event to a real file on the rootfs that
#    survives the app dying and is readable with `cat /var/log/build_agent.log`.
config :build_agent, :logger, [
  # syslog_handler retired (B-312): ops_center_runtime's VictoriaLogsLogger now ships
  # logs directly to VictoriaLogs with the canonical fields, so the UDP→rsyslog
  # hop was a redundant double-ship. The file_handler stays (B-135 durable log).
  {:handler, :file_handler, :logger_std_h,
   %{level: :info, config: %{type: {:file, ~c"/var/log/build_agent.log"}}}}
]
