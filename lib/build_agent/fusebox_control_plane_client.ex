defmodule BuildAgent.FuseboxControlPlaneClient do
  @moduledoc """
  Thin RPC bridge to `Fusebox.ControlPlane` running on a Fusebox node.

  The build agent runs in the build VM, not on a Fusebox host. The
  bootable `.ext4` lives on the Fusebox host's filesystem, not on the
  build VM, so artifact registration (sha256 + atomic copy to the
  canonical content-addressed path) must run **on the Fusebox host**.

  This module is the only thing that imports the Fusebox module name.
  Tests inject a stub via `Application.put_env(:build_agent,
  :fusebox_control_plane_client, MyStub)` rather than spinning up a
  real distributed BEAM cluster.

  See `Fusebox.ControlPlane.register_artifact/3` for the wire contract.
  """

  require Logger

  alias BuildAgent.HostDaemonClient

  @rpc_timeout 300_000

  @typedoc """
  Result of a successful registration. Mirrors the Fusebox-side return.
  """
  @type registration_ok :: %{
          artifact_hash: String.t(),
          artifact_path: String.t(),
          size_bytes: non_neg_integer()
        }

  @doc """
  Register a build artifact on the Fusebox host.

  Hands a *source path on the Fusebox host* to
  `Fusebox.ControlPlane.register_artifact/3` over Erlang distribution
  (potentially relayed via the local Fusebox node — see
  `BuildAgent.HostDaemonClient.relay_rpc/5`).

  ## Opts
    * `:fusebox_node` — explicit target node; falls back to the
      configured default.
    * `:rpc_opts` — keyword list forwarded to
      `Fusebox.ControlPlane.register_artifact/3`.

  ## Returns
    * `{:ok, registration_ok()}` on success.
    * `{:error, term()}` on RPC transport failure or a Fusebox-side
      error (e.g. `:source_not_found`).
  """
  @spec register_artifact(String.t(), String.t(), keyword()) ::
          {:ok, registration_ok()} | {:error, term()}
  def register_artifact(project_slug, source_path, opts \\ [])
      when is_binary(project_slug) and is_binary(source_path) do
    rpc_opts = Keyword.get(opts, :rpc_opts, [])
    timeout = Keyword.get(opts, :timeout, @rpc_timeout)

    relay_opts =
      case Keyword.get(opts, :fusebox_node) do
        nil -> []
        node -> [fusebox_node: node]
      end

    case HostDaemonClient.relay_rpc(
           relay_opts,
           Fusebox.ControlPlane,
           :register_artifact,
           [project_slug, source_path, rpc_opts],
           timeout
         ) do
      {:ok, %{artifact_hash: _, artifact_path: _, size_bytes: _} = ok} ->
        {:ok, ok}

      {:ok, {:ok, %{artifact_hash: _, artifact_path: _, size_bytes: _} = ok}} ->
        # `relay_rpc/5` wraps a bare `{:ok, _}` from the remote in another
        # `{:ok, _}`; unwrap.
        {:ok, ok}

      {:ok, {:error, reason}} ->
        {:error, reason}

      {:error, _} = err ->
        err

      other ->
        Logger.warning(
          "FuseboxControlPlaneClient.register_artifact unexpected response: #{inspect(other)}"
        )

        {:error, {:unexpected_rpc_response, other}}
    end
  end
end
