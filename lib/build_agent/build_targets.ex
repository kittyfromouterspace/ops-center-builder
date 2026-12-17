defmodule BuildAgent.BuildTargets do
  @moduledoc """
  Shared helpers for splitting a build's `targets` list into
  primary / additional servers.

  Used by `BuildAgent.BuildPipeline.register_artifact_safe/1` and
  `BuildAgent.ImageBaker.register_image_artifact/3` so both content-
  addressed registration paths agree on which server is "primary"
  (the one the artifact was first written to) versus "additional"
  (replicas that need a copy).
  """

  @doc """
  Split a build's targets into `{primary_target, primary_server,
  additional_servers}`.

  * `primary_target` — the full target map for the chosen primary server,
    or `nil` if `build.targets` is empty.
  * `primary_server` — the primary server's name (string). Falls back
    to `build.server_name`, then the configured `:server_name` (the host
    this builder runs on, `SERVER_NAME`).
  * `additional_servers` — the unique list of other server names the
    artifact should also land on, with `nil`s and the primary stripped.
  """
  @spec split(map()) :: {map() | nil, String.t() | nil, [String.t()]}
  def split(build) do
    targets = List.wrap(build.targets)
    primary_target = List.first(targets)

    primary_server =
      (primary_target && primary_target[:server_name]) ||
        Map.get(build, :server_name) ||
        Application.get_env(:build_agent, :server_name)

    additional_servers =
      targets
      |> Enum.map(& &1[:server_name])
      |> Enum.reject(&(&1 == primary_server or is_nil(&1)))
      |> Enum.uniq()

    {primary_target || %{}, primary_server, additional_servers}
  end

  @doc "Add `:fusebox_node` to opts only when non-nil."
  @spec maybe_put_fusebox_node(map(), atom() | nil) :: map()
  def maybe_put_fusebox_node(opts, nil), do: opts
  def maybe_put_fusebox_node(opts, node), do: Map.put(opts, :fusebox_node, node)
end
