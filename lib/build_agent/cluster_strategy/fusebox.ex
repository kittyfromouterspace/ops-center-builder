defmodule BuildAgent.ClusterStrategy.Fusebox do
  @moduledoc """
  libcluster strategy for maintaining the Build Agent's connection to Fusebox.

  The build agent runs with `-connect_all false` to prevent Erlang's global
  module from disrupting connections. This strategy polls periodically to
  keep the local Fusebox node connected, so RPC calls don't need to
  establish a connection on every request.

  ## Configuration

      config :libcluster,
        topologies: [
          fusebox: [
            strategy: BuildAgent.ClusterStrategy.Fusebox,
            config: [
              nodes: [:"fusebox@10.0.0.1"],
              polling_interval: 10_000
            ]
          ]
        ]
  """

  use GenServer

  alias Cluster.Strategy.State

  @default_polling_interval 10_000

  def start_link([%State{} = state]) do
    GenServer.start_link(__MODULE__, [state])
  end

  @impl true
  def init([%State{config: config} = state]) do
    nodes = Keyword.get(config, :nodes, [])
    interval = Keyword.get(config, :polling_interval, @default_polling_interval)

    {:ok, %{state: state, nodes: nodes, interval: interval}, 0}
  end

  @impl true
  def handle_info(:timeout, state), do: handle_info(:poll, state)

  def handle_info(:poll, %{state: cluster_state, nodes: nodes, interval: interval} = state) do
    Cluster.Strategy.connect_nodes(
      cluster_state.topology,
      cluster_state.connect,
      cluster_state.list_nodes,
      nodes
    )

    Process.send_after(self(), :poll, interval)
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}
end
