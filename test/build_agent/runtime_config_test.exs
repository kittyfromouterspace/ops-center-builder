defmodule BuildAgent.RuntimeConfigTest do
  # config/runtime.exs: the control-plane bearer is this worker's own
  # build-worker grant. The shared INTERNAL_API_TOKEN is never used in its
  # place — the control plane refuses the shared bearer on build routes.
  use ExUnit.Case, async: false

  @vars ~w(OPS_CENTER_BUILD_TOKEN INTERNAL_API_TOKEN)

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {k, v} <- saved, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    :ok
  end

  defp internal_api_token(env) do
    for {k, v} <- env, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))

    "config/runtime.exs"
    |> Config.Reader.read!(env: :test)
    |> get_in([:build_agent, :internal_api_token])
  end

  test "uses OPS_CENTER_BUILD_TOKEN" do
    assert internal_api_token(%{
             "OPS_CENTER_BUILD_TOKEN" => "grant",
             "INTERNAL_API_TOKEN" => "shared"
           }) ==
             "grant"
  end

  test "does not fall back to INTERNAL_API_TOKEN" do
    assert internal_api_token(%{
             "OPS_CENTER_BUILD_TOKEN" => nil,
             "INTERNAL_API_TOKEN" => "shared"
           }) ==
             nil

    assert internal_api_token(%{"OPS_CENTER_BUILD_TOKEN" => "", "INTERNAL_API_TOKEN" => "shared"}) ==
             nil
  end
end
