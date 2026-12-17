defmodule BuildAgent.Application do
  @moduledoc false

  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    Logger.add_handlers(:build_agent)
    Logger.info("BOOT: build_agent #{Application.spec(:build_agent, :vsn)} starting on #{node()}")

    case BuildAgent.OpsCenterClient.transport_check(
           Application.get_env(:build_agent, :ops_center_url)
         ) do
      :ok -> :ok
      {:warn, msg} -> Logger.warning("BOOT: #{msg}")
      {:error, reason} -> Logger.warning("BOOT: #{reason} (set OPS_CENTER_URL)")
    end

    # B-135: no HTTP server. The build_agent is a pull-mode worker; the
    # reconciler proves liveness via the ops_center heartbeat (which reports health
    # unconditionally — it does not probe an HTTP endpoint), not via HTTP.
    # The former loopback Bandit listener served only a /health nothing could
    # reach (B-041 bound it to 127.0.0.1; the reconciler is HTTP-less for this
    # project per B-126) plus 410'd /builds stubs. It sat *ahead of* the
    # QueuePoller in the supervision tree, so any stall starting it (e.g. a
    # :4001 race with a lingering beam across a recreate-swap) would silently
    # stop claiming while ops_center still heartbeated :ok — the 2026-06-09 wedge
    # shape. Removed along with BuildAgent.Router and the bandit/plug deps.
    children =
      [
        {Cluster.Supervisor,
         [Application.get_env(:libcluster, :topologies, []), [name: BuildAgent.ClusterSupervisor]]},
        BuildAgent.BuildTracker,
        {Task.Supervisor, name: BuildAgent.TaskSupervisor}
      ] ++ pg_pool_child() ++ queue_poller_child()

    # B-135: start children one at a time, logging each, so a child that hangs
    # or crashes at boot is pinpointed in /var/log/build_agent.log — the
    # 2026-06-09 wedge halted the app with zero clue which child died. As a
    # bonus this makes boot resilient: a failing child (e.g. libcluster with no
    # distribution) logs an error instead of aborting the whole tree, so the
    # QueuePoller still comes up and claims.
    {:ok, sup} =
      Supervisor.start_link([], strategy: :one_for_one, name: BuildAgent.Supervisor)

    Enum.each(children, fn child ->
      id = child_id(child)
      Logger.info("BOOT: starting child #{inspect(id)}")

      case Supervisor.start_child(sup, child) do
        {:ok, _} -> Logger.info("BOOT: started #{inspect(id)}")
        {:ok, _, _} -> Logger.info("BOOT: started #{inspect(id)}")
        {:error, {:already_started, _}} -> Logger.info("BOOT: already started #{inspect(id)}")
        other -> Logger.error("BOOT: child #{inspect(id)} did NOT start: #{inspect(other)}")
      end
    end)

    Logger.info(
      "BOOT: build_agent supervision tree up (#{length(Supervisor.which_children(sup))} children)"
    )

    {:ok, sup}
  end

  defp child_id(%{id: id}), do: id
  defp child_id({mod, _arg}), do: mod
  defp child_id(mod) when is_atom(mod), do: mod
  defp child_id(other), do: other

  # The pull-mode poller. In test, the application starts but tests
  # drive their own poller instances.
  defp queue_poller_child do
    if Application.get_env(:build_agent, :start_queue_poller, true) do
      [BuildAgent.QueuePoller]
    else
      []
    end
  end

  # Direct Postgres write pool. Started only when DATABASE_URL or POSTGRES_URL
  # is set. Falls back gracefully to the HTTP path when not configured.
  defp pg_pool_child do
    case BuildAgent.PgWriter.pool_child_spec() do
      nil -> []
      spec -> [spec]
    end
  end
end
