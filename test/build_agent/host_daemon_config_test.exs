defmodule BuildAgent.HostDaemonConfigTest do
  # async: false — mutates :build_agent application env.
  use ExUnit.Case, async: false

  alias BuildAgent.HostDaemonClient

  setup do
    prev_node = Application.get_env(:build_agent, :fusebox_default_node)
    prev_map = Application.get_env(:build_agent, :host_address_map)

    on_exit(fn ->
      restore(:fusebox_default_node, prev_node)
      restore(:host_address_map, prev_map)
    end)
  end

  test "the default host-daemon node comes from config, with no built-in address" do
    Application.put_env(:build_agent, :fusebox_default_node, :"fusebox@10.0.0.1")
    assert HostDaemonClient.default_node() == :"fusebox@10.0.0.1"

    Application.delete_env(:build_agent, :fusebox_default_node)

    assert_raise ArgumentError, ~r/FUSEBOX_DEFAULT_NODE/, fn ->
      HostDaemonClient.default_node()
    end
  end

  test "peer URLs map to node names through the configured address map" do
    Application.put_env(:build_agent, :host_address_map, %{"192.0.2.1" => "10.0.0.1"})
    assert HostDaemonClient.node_for_url("http://192.0.2.1:9090") == :"fusebox@10.0.0.1"
    assert HostDaemonClient.node_for_url("http://10.9.9.9:9090") == :"fusebox@10.9.9.9"
  end

  test "an unset address map leaves addresses unchanged" do
    Application.delete_env(:build_agent, :host_address_map)
    assert HostDaemonClient.node_for_url("http://192.0.2.1:9090") == :"fusebox@192.0.2.1"
  end

  defp restore(key, nil), do: Application.delete_env(:build_agent, key)
  defp restore(key, value), do: Application.put_env(:build_agent, key, value)
end
