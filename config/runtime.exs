import Config

# Boot-time sealed-secret bundle. MUST run before any System.get_env below so
# the runtime config reads the bundle values (tokens, host-daemon cookie).
# bootstrap!/0 also applies the Erlang distribution cookie via
# :erlang.set_cookie/1 (off-disk).
#
# Gated on the boot token's presence: a reconciler-managed VM gets
# `/run/ops/boot-token` from the host daemon at start and fetches its bundle;
# a statically provisioned VM gets its environment from /etc/app.env instead.
# Only a release (:prod) consumes the token, so `mix test` on a fleet VM never
# fetches the VM's bundle.
if config_env() == :prod and File.exists?("/run/ops/boot-token") do
  OpsCenter.Runtime.Secrets.bootstrap!()
end

blank_to_nil = fn
  nil -> nil
  "" -> nil
  value -> value
end

fusebox_default_node =
  case blank_to_nil.(System.get_env("FUSEBOX_DEFAULT_NODE")) do
    nil -> nil
    node -> String.to_atom(node)
  end

# Build sandbox (B-4839). Repository code runs in a bubblewrap sandbox as an
# unprivileged uid unless BUILD_SANDBOX=off. With the sandbox on and bwrap
# (or, as root, setpriv) missing, untrusted build steps are refused.
parse_id = fn name, default ->
  case Integer.parse(System.get_env(name) || "") do
    {id, ""} when id > 0 -> id
    _ -> default
  end
end

config :build_agent,
  build_sandbox: BuildAgent.Sandbox.parse_mode(System.get_env("BUILD_SANDBOX")),
  build_sandbox_uid: parse_id.("BUILD_SANDBOX_UID", 10_001),
  build_sandbox_gid: parse_id.("BUILD_SANDBOX_GID", 10_001)

config :build_agent,
  # The local host daemon's Erlang node name, e.g. `fusebox@10.0.0.1`.
  # Required at runtime; there is no built-in default address.
  fusebox_default_node: fusebox_default_node,
  # Optional: addresses that appear in peer URLs (e.g. a VM-bridge gateway)
  # mapped to the address the host daemon's node name uses.
  # Format: "192.0.2.1=10.0.0.1,192.0.2.2=10.0.0.2".
  host_address_map:
    (System.get_env("HOST_ADDRESS_MAP") || "")
    |> String.split(",", trim: true)
    |> Enum.flat_map(fn pair ->
      case String.split(String.trim(pair), "=", parts: 2) do
        [from, to] when from != "" and to != "" -> [{String.trim(from), String.trim(to)}]
        _ -> []
      end
    end)
    |> Map.new(),
  # Name of the host this builder runs on: the artifact is registered there
  # first (that is where the release tarball is written).
  server_name: blank_to_nil.(System.get_env("SERVER_NAME")),
  # Control-plane base URL. No default: set it, or let the builder discover the
  # control plane through the host daemon. Plaintext http is only expected on
  # loopback or a private network (warned about at boot otherwise).
  ops_center_url: blank_to_nil.(System.get_env("OPS_CENTER_URL")),
  # Bearer for the control plane's internal API. Prefer this worker's own
  # build-worker grant (OPS_CENTER_BUILD_TOKEN); the shared INTERNAL_API_TOKEN
  # is a migration fallback that the control plane can refuse on build routes.
  internal_api_token:
    blank_to_nil.(System.get_env("OPS_CENTER_BUILD_TOKEN")) ||
      blank_to_nil.(System.get_env("INTERNAL_API_TOKEN")),
  # GitHub organisation whose private repositories are routed to per-repo
  # deploy keys (DEPLOY_KEY_<SLUG>). Unset: no insteadOf rewrites.
  github_org: blank_to_nil.(System.get_env("GITHUB_ORG")),
  # Extra known_hosts lines for git servers other than github.com (GitHub's
  # published host keys are pinned in the code).
  extra_known_hosts: blank_to_nil.(System.get_env("EXTRA_KNOWN_HOSTS"))

# libcluster keeps the connection to the local host daemon open.
config :libcluster,
  topologies: [
    fusebox: [
      strategy: BuildAgent.ClusterStrategy.Fusebox,
      config: [
        nodes: List.wrap(fusebox_default_node),
        polling_interval: 10_000
      ]
    ]
  ]
