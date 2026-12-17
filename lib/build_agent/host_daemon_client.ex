defmodule BuildAgent.HostDaemonClient do
  @moduledoc """
  Client for communicating with Fusebox nodes via `:rpc.call`.

  Fusebox runs on bare metal servers as a BEAM node, replacing the old
  fc-hostd Python HTTP daemon. This module preserves the same public API
  (get/post/delete + convenience methods) so the build pipeline doesn't
  need to change — but internally routes everything through Erlang RPC.

  Configuration (via application config / runtime.exs):
    - `:fusebox_default_node` — the local host daemon's node name (required,
      `FUSEBOX_DEFAULT_NODE`)
    - `:host_address_map` — optional map from an address that appears in peer
      URLs (e.g. a VM-bridge gateway) to the address the host daemon's node
      name uses (`HOST_ADDRESS_MAP="192.0.2.1=10.0.0.1,..."`)
  """

  require Logger

  @rpc_timeout 30_000
  @start_vm_timeout 180_000
  @exec_timeout 120_000

  # ---- Public API (same signatures as before) ----

  @doc "GET request — routes to the appropriate Fusebox RPC call based on path."
  def get(path, opts \\ []) do
    node = resolve_node(opts)
    timeout = Keyword.get(opts, :timeout, @rpc_timeout)
    Logger.debug("Fusebox GET #{path} -> #{node}")
    route_get(node, path, timeout)
  end

  @doc "POST request — routes to the appropriate Fusebox RPC call based on path."
  def post(path, body, opts \\ []) do
    node = resolve_node(opts)
    timeout = Keyword.get(opts, :timeout, @rpc_timeout)
    Logger.debug("Fusebox POST #{path} -> #{node}")
    route_post(node, path, body, timeout)
  end

  @doc "DELETE request — routes to the appropriate Fusebox RPC call based on path."
  def delete(path, opts \\ []) do
    node = resolve_node(opts)
    timeout = Keyword.get(opts, :timeout, @rpc_timeout)
    Logger.debug("Fusebox DELETE #{path} -> #{node}")
    route_delete(node, path, timeout)
  end

  @doc "Start a VM (uses longer timeout)."
  def start_vm(body, opts \\ []) do
    node = resolve_node(opts)
    Logger.debug("Fusebox start_vm #{inspect(body[:name] || body["name"])} -> #{node}")

    name = body[:name] || body["name"]
    vm_opts = build_vm_opts(body)

    case rpc(node, Fusebox.VM, :start, [name, vm_opts], @start_vm_timeout) do
      {:ok, result} ->
        ip = body[:ip] || body["ip"]
        {:ok, %{"name" => name, "ip" => ip, "data" => result}}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  B-121: ask Fusebox which of `binaries` are absent from the project's base
  image (prebaked base / runtime-base). Returns `{:ok, missing}` or
  `{:error, reason}` (the preflight skips rather than blocks on an error).
  """
  def missing_binaries(slug, binaries, opts \\ []) do
    node = resolve_node(opts)
    timeout = Keyword.get(opts, :timeout, @rpc_timeout)
    rpc(node, Fusebox.Image, :missing_binaries_for_slug, [slug, binaries], timeout)
  end

  @doc "Execute a command in a VM (uses exec timeout)."
  def vm_exec(vm_name, command, opts \\ []) do
    node = resolve_node(opts)
    timeout = Keyword.get(opts, :timeout, @exec_timeout)
    Logger.debug("Fusebox vm_exec #{vm_name}: #{String.slice(command, 0..80)} -> #{node}")

    case rpc(node, Fusebox.SSH, :exec, [vm_name, command], timeout) do
      {:ok, %{stdout: stdout, stderr: stderr, exit_code: code}} ->
        {:ok, %{"stdout" => stdout, "stderr" => stderr, "exit_code" => code}}

      {:ok, result} when is_map(result) ->
        # Handle both atom and string keys
        {:ok,
         %{
           "stdout" => result[:stdout] || result["stdout"] || "",
           "stderr" => result[:stderr] || result["stderr"] || "",
           "exit_code" => result[:exit_code] || result["exit_code"] || 0
         }}

      {:ok, output} when is_binary(output) ->
        {:ok, %{"stdout" => output, "stderr" => "", "exit_code" => 0}}

      {:error, _} = error ->
        error
    end
  end

  @doc "Wait for app-ready signal (blocks until signal or timeout)."
  def wait_ready(vm_name, opts \\ []) do
    node = resolve_node(opts)
    Logger.debug("Fusebox wait_ready #{vm_name} -> #{node}")
    rpc(node, Fusebox.VM, :wait_ready, [vm_name, 60_000], 90_000)
  end

  @doc "Execute a command on the host."
  def host_exec(command, opts \\ []) do
    node = resolve_node(opts)
    timeout = Keyword.get(opts, :timeout, @exec_timeout)
    Logger.debug("Fusebox host_exec: #{String.slice(command, 0..80)} -> #{node}")
    route_host_exec(node, command, timeout)
  end

  @doc "The local host daemon's node name (`:fusebox_default_node`). Raises when unset."
  def default_node do
    case Application.get_env(:build_agent, :fusebox_default_node) do
      node when is_atom(node) and not is_nil(node) ->
        node

      _ ->
        raise ArgumentError,
              "FUSEBOX_DEFAULT_NODE is not configured (the local host daemon's node name)"
    end
  end

  @doc "The host daemon node name for a peer URL, via `:host_address_map`."
  def node_for_url(url) do
    uri = URI.parse(url)
    ip = Map.get(Application.get_env(:build_agent, :host_address_map) || %{}, uri.host, uri.host)
    :"fusebox@#{ip}"
  end

  # ---- GET routing ----

  defp route_get(node, "/api/v1/vms", _timeout) do
    case rpc(node, Fusebox.VM, :list, []) do
      {:ok, vms} -> {:ok, %{"data" => %{"vms" => format_vm_list(vms)}}}
      {:error, _} = error -> error
    end
  end

  defp route_get(node, "/api/v1/vms/" <> rest, timeout) do
    cond do
      String.contains?(rest, "/health") ->
        route_health_check(node, rest, timeout)

      String.contains?(rest, "/wait-ready") ->
        route_wait_ready(node, rest, timeout)

      true ->
        # VM status
        name = rest |> String.split("?") |> List.first()

        case rpc(node, Fusebox.VM, :status, [name]) do
          {:ok, status} -> {:ok, %{"data" => format_vm(status)}}
          {:error, _} = error -> error
        end
    end
  end

  defp route_get(_node, path, _timeout) do
    {:error, "unrecognized GET path: #{path}"}
  end

  defp route_health_check(node, rest, _timeout) do
    # rest is like "vm-name/health?path=%2Fhealth&port=4000"
    [name_part | _] = String.split(rest, "/health")
    name = name_part

    # Parse query params
    query_part =
      case String.split(rest, "?") do
        [_, q] -> URI.decode_query(q)
        _ -> %{}
      end

    port = parse_int(query_part["port"], 4000)
    path = query_part["path"] || "/health"

    case rpc(node, Fusebox.Health, :vm_health, [name, [port: port, path: path]]) do
      {:ok, _} -> {:ok, %{"ok" => true, "status" => "healthy"}}
      {:error, _} = error -> error
    end
  end

  defp route_wait_ready(node, rest, _timeout) do
    [name_part | _] = String.split(rest, "/wait-ready")
    name = name_part

    query_part =
      case String.split(rest, "?") do
        [_, q] -> URI.decode_query(q)
        _ -> %{}
      end

    timeout_secs = parse_int(query_part["timeout"], 60)

    case rpc(
           node,
           Fusebox.VM,
           :wait_ready,
           [name, timeout_secs * 1000],
           (timeout_secs + 30) * 1000
         ) do
      {:ok, _} -> {:ok, %{"ok" => true}}
      {:error, _} = error -> error
    end
  end

  # ---- POST routing ----

  defp route_post(node, "/api/v1/vms", body, _timeout) do
    # start_vm via POST path — delegate to start_vm logic
    name = body[:name] || body["name"]
    vm_opts = build_vm_opts(body)

    case rpc(node, Fusebox.VM, :start, [name, vm_opts], @start_vm_timeout) do
      {:ok, result} ->
        ip = body[:ip] || body["ip"]
        {:ok, %{"name" => name, "ip" => ip, "data" => result}}

      {:error, _} = error ->
        error
    end
  end

  defp route_post(node, "/api/v1/host/exec", body, timeout) do
    command = body[:command] || body["command"]
    route_host_exec(node, command, timeout)
  end

  defp route_post(node, "/api/v1/images/inject", body, timeout) do
    inject_opts =
      [
        base_image: body[:base_image] || body["base_image"],
        fallback_base_image: body[:fallback_base_image] || body["fallback_base_image"],
        tarball: body[:tarball] || body["tarball"],
        output_image: body[:output_image] || body["output_image"],
        env_file: body[:env_file] || body["env_file"],
        packages_file: body[:packages_file] || body["packages_file"]
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    case rpc(node, Fusebox.Image, :inject, [inject_opts], timeout) do
      {:ok, _} -> {:ok, %{"ok" => true}}
      {:error, _} = error -> error
    end
  end

  defp route_post(node, "/api/v1/files/pull", body, timeout) do
    peer_url = body[:peer_url] || body["peer_url"]
    remote_path = body[:remote_path] || body["remote_path"]
    local_path = body[:local_path] || body["local_path"]
    peer_node = node_for_url(peer_url)

    case rpc(
           node,
           Fusebox.FileTransfer,
           :pull_from_peer,
           [peer_node, remote_path, local_path],
           timeout
         ) do
      {:ok, _} -> {:ok, %{"ok" => true}}
      {:error, _} = error -> error
    end
  end

  # Push a file FROM the source node TO a target node. Used for cross-cluster
  # transfers where the target can't pull (different cookie, one-way trust).
  # The source node sets the target's cookie before connecting.
  defp route_post(node, "/api/v1/files/push", body, timeout) do
    target_url = body[:target_url] || body["target_url"]
    local_path = body[:local_path] || body["local_path"]
    remote_path = body[:remote_path] || body["remote_path"]
    cookie = body[:cookie] || body["cookie"]
    target_node = node_for_url(target_url)

    opts = if cookie, do: [cookie: String.to_atom(cookie)], else: []

    case rpc(
           node,
           Fusebox.FileTransfer,
           :send_to_peer,
           [target_node, local_path, remote_path, opts],
           timeout
         ) do
      {:ok, _} -> {:ok, %{"ok" => true}}
      {:error, _} = error -> error
    end
  end

  defp route_post(node, "/api/v1/vms/" <> rest, body, timeout) do
    cond do
      String.contains?(rest, "/exec") ->
        # vm_exec via path
        name = rest |> String.split("/exec") |> List.first()
        command = body[:command] || body["command"]

        case rpc(node, Fusebox.SSH, :exec, [name, command], timeout) do
          {:ok, %{stdout: stdout, stderr: stderr, exit_code: code}} ->
            {:ok, %{"stdout" => stdout, "stderr" => stderr, "exit_code" => code}}

          {:ok, result} when is_map(result) ->
            {:ok,
             %{
               "stdout" => result[:stdout] || result["stdout"] || "",
               "stderr" => result[:stderr] || result["stderr"] || "",
               "exit_code" => result[:exit_code] || result["exit_code"] || 0
             }}

          {:ok, output} when is_binary(output) ->
            {:ok, %{"stdout" => output, "stderr" => "", "exit_code" => 0}}

          {:error, _} = error ->
            error
        end

      true ->
        {:error, "unrecognized POST path: /api/v1/vms/#{rest}"}
    end
  end

  defp route_post(node, "/api/v1/env/" <> slug, body, _timeout) do
    content = body[:content] || body["content"]

    case rpc(node, Fusebox.Env, :write, [slug, content]) do
      {:ok, _} -> {:ok, %{"ok" => true}}
      {:error, _} = error -> error
    end
  end

  defp route_post(_node, path, _body, _timeout) do
    {:error, "unrecognized POST path: #{path}"}
  end

  # ---- DELETE routing ----

  defp route_delete(node, "/api/v1/vms/" <> rest, timeout) do
    # rest is like "vm-name?force=true"
    name = rest |> String.split("?") |> List.first()

    force =
      case String.split(rest, "?") do
        [_, q] -> String.contains?(q, "force=true")
        _ -> false
      end

    case rpc(node, Fusebox.VM, :stop, [name, [force: force]], timeout) do
      {:ok, _} -> {:ok, %{"ok" => true}}
      {:error, _} = error -> error
    end
  end

  defp route_delete(_node, path, _timeout) do
    {:error, "unrecognized DELETE path: #{path}"}
  end

  # ---- Host exec command routing ----

  defp route_host_exec(node, command, timeout) do
    result = parse_and_dispatch_host_exec(node, command, timeout)

    case result do
      {:ok, _} -> {:ok, %{"ok" => true, "exit_code" => 0}}
      {:error, _} = error -> error
    end
  end

  defp parse_and_dispatch_host_exec(node, command, timeout) do
    cond do
      match = Regex.run(~r/^mkdir -p (.+)$/, command) ->
        [_, dir] = match
        rpc(node, Fusebox.FS, :ensure_dir, [String.trim(dir)], timeout)

      match = Regex.run(~r/^ln -sfn (.+?) (.+)$/, command) ->
        [_, target, link] = match
        rpc(node, Fusebox.FS, :symlink, [String.trim(target), String.trim(link)], timeout)

      Regex.match?(~r/^scp -i/, command) ->
        # Run SCP via shell (fusebox user has the SSH keys and can reach build VMs)
        rpc(node, Fusebox.Shell, :exec, [command], timeout)

      match = Regex.run(~r/^tar -xzf (.+?) --strip-components=(\d+) -C (.+)$/, command) ->
        [_, file, strip, dir] = match
        strip_n = String.to_integer(strip)

        rpc(
          node,
          Fusebox.FS,
          :extract_tarball,
          [String.trim(file), String.trim(dir), [strip_components: strip_n]],
          timeout
        )

      match = Regex.run(~r/^chown -R (\S+):(\S+) (.+)$/, command) ->
        [_, user, group, path] = match
        rpc(node, Fusebox.FS, :chown, [String.trim(path), user, group], timeout)

      match = Regex.run(~r/^chown (\S+):(\S+) (.+)$/, command) ->
        [_, user, group, path] = match
        rpc(node, Fusebox.FS, :chown, [String.trim(path), user, group], timeout)

      match = Regex.run(~r/^systemctl restart (.+)$/, command) ->
        [_, service] = match
        rpc(node, Fusebox.Systemd, :action, [:restart, String.trim(service)], timeout)

      match = Regex.run(~r/^curl -sf (.+)$/, command) ->
        [_, url] = match
        rpc(node, Fusebox.Health, :http_check, [String.trim(url)], timeout)

      match = Regex.run(~r/^cp (.+?) (.+)$/, command) ->
        [_, src, dst] = match
        rpc(node, Fusebox.FS, :copy, [String.trim(src), String.trim(dst)], timeout)

      match = Regex.run(~r/^rm -rf (.+)$/, command) ->
        [_, path] = match
        rpc(node, Fusebox.FS, :rm_rf, [String.trim(path)], timeout)

      match = Regex.run(~r/^test -f (.+)$/, command) ->
        [_, path] = match
        rpc(node, Fusebox.FS, :exists?, [String.trim(path)], timeout)

      true ->
        # Unrecognized command — run as raw shell command
        Logger.debug(
          "Fusebox host_exec: unrecognized command pattern, using Shell.exec: #{String.slice(command, 0..80)}"
        )

        rpc(node, Fusebox.Shell, :exec, [command], timeout)
    end
  end

  # ---- Node resolution ----

  @doc "Resolve the Fusebox node from opts (fusebox_node, base_url, or default)."
  def resolve_node(opts) do
    cond do
      node = Keyword.get(opts, :fusebox_node) ->
        if is_atom(node), do: node, else: String.to_atom(node)

      url = Keyword.get(opts, :base_url) ->
        node_for_url(url)

      true ->
        default_node()
    end
  end

  @doc """
  Execute an RPC call on a potentially remote Fusebox node.

  The build agent can only reach the local Fusebox node directly (via fc-bridge
  → mgmt VXLAN). For remote Fusebox nodes, this relays through the local node
  which forwards via the Fusebox cluster mesh.

  Accepts either opts (with :fusebox_node) or a direct target node atom.
  """
  def relay_rpc(opts_or_node, module, function, args, timeout \\ @rpc_timeout) do
    target =
      cond do
        is_atom(opts_or_node) -> opts_or_node
        is_list(opts_or_node) -> resolve_node(opts_or_node)
        true -> default_node()
      end

    local = default_node()
    ensure_connected(local)

    if target == local do
      rpc(local, module, function, args, timeout)
    else
      # Relay: local_fusebox → :rpc.call(remote_fusebox, module, function, args)
      Logger.info("Relay RPC: #{local} → #{target} #{module}.#{function}/#{length(args)}")

      case call_with_reconnect(
             local,
             :rpc,
             :call,
             [target, module, function, args, timeout],
             timeout + 5_000
           ) do
        {:badrpc, reason} ->
          Logger.error(
            "Relay RPC failed #{local}→#{target} #{module}.#{function}: #{inspect(reason)}"
          )

          {:error, "RPC failed: #{inspect(reason)}"}

        {:error, _} = error ->
          error

        {:ok, _} = ok ->
          ok

        :ok ->
          {:ok, :ok}

        other ->
          {:ok, other}
      end
    end
  end

  # ---- RPC wrapper ----

  # All RPC calls go through this function, which transparently relays
  # through the local Fusebox node when the target is remote (unreachable
  # from the build VM's network). This means the build agent only needs
  # direct BEAM connectivity to the local Fusebox — all cross-server
  # operations are relayed via the Fusebox cluster mesh.
  defp rpc(target, module, function, args, timeout \\ @rpc_timeout) do
    local = default_node()

    if target == local do
      # Local node — call directly
      Logger.debug("RPC #{target} #{module}.#{function}/#{length(args)}")

      normalize_rpc_result(
        call_with_reconnect(target, module, function, args, timeout),
        target,
        module,
        function
      )
    else
      # Remote node — relay through local Fusebox
      Logger.info("Relay RPC #{local} → #{target} #{module}.#{function}/#{length(args)}")

      normalize_rpc_result(
        call_with_reconnect(
          local,
          :rpc,
          :call,
          [target, module, function, args, timeout],
          timeout + 5_000
        ),
        target,
        module,
        function
      )
    end
  end

  # A heavy `mix compile` can starve this node's net-tick long enough for
  # Fusebox to drop the dist link, so the bake/register RPC returns
  # {:badrpc, :nodedown}. ensure_connected polls for the reconnect; on a
  # transient :nodedown we disconnect + retry (libcluster re-establishes the
  # link within ~10s). Fusebox.Image.bake is content-addressed/idempotent, so
  # a retry re-produces the same artifact. Only :nodedown is retried — a
  # :timeout may mean the remote op is still running, so it's surfaced as-is.
  @rpc_reconnect_retries 5

  defp call_with_reconnect(
         node,
         module,
         function,
         args,
         timeout,
         retries \\ @rpc_reconnect_retries
       ) do
    ensure_connected(node)

    case :rpc.call(node, module, function, args, timeout) do
      {:badrpc, :nodedown} when retries > 0 ->
        Logger.warning(
          "rpc #{inspect(module)}.#{function}/#{length(args)} -> :nodedown; " <>
            "reconnect+retry (#{retries} left)"
        )

        Node.disconnect(node)
        Process.sleep(2_000)
        call_with_reconnect(node, module, function, args, timeout, retries - 1)

      result ->
        result
    end
  end

  defp normalize_rpc_result(result, node, module, function) do
    case result do
      {:badrpc, reason} ->
        Logger.error("RPC failed #{node} #{module}.#{function}: #{inspect(reason)}")
        {:error, "RPC failed: #{inspect(reason)}"}

      {:error, _} = error ->
        error

      {:ok, _} = ok ->
        ok

      :ok ->
        {:ok, :ok}

      other ->
        # Some Fusebox functions may return bare values
        {:ok, other}
    end
  end

  @doc """
  Ensure the BEAM node is connected, polling briefly if needed.

  A heavy `mix compile` can starve this node's net-tick long enough for
  Fusebox to drop the dist link (60s tick timeout); libcluster reconnects
  within ~10s. A single `Node.connect` + 100ms sleep loses that race and the
  caller's `:rpc.call` returns `:nodedown`. Poll for up to ~15s instead.
  """
  def ensure_connected(node) do
    ensure_connected(node, System.monotonic_time(:millisecond) + 15_000)
  end

  defp ensure_connected(node, deadline) do
    cond do
      node in Node.list() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        :ok

      true ->
        maybe_set_cross_cluster_cookie(node)
        Logger.info("Reconnecting to #{node}...")
        Node.connect(node)
        Process.sleep(1_000)
        ensure_connected(node, deadline)
    end
  end

  defp maybe_set_cross_cluster_cookie(_node), do: :ok

  # ---- VM helpers ----

  defp build_vm_opts(body) do
    [
      image: body[:image] || body["image"],
      memory: body[:memory] || body["memory"],
      cpu: body[:cpu] || body["cpu"],
      ip: body[:ip] || body["ip"],
      persistent: body[:persistent] || body["persistent"],
      cluster_bridge: body[:cluster_bridge] || body["cluster_bridge"],
      cluster_ip: body[:cluster_ip] || body["cluster_ip"]
    ]
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp format_vm_list(vms) when is_list(vms) do
    Enum.map(vms, &format_vm/1)
  end

  defp format_vm_list(_), do: []

  defp format_vm(%{name: name, status: status, ip: ip} = vm) do
    %{
      "name" => name,
      "status" => to_string(status),
      "ip" => ip
    }
    |> maybe_put("pid", Map.get(vm, :pid))
    |> maybe_put("memory", Map.get(vm, :memory))
    |> maybe_put("cpu", Map.get(vm, :cpu))
  end

  defp format_vm(vm) when is_map(vm) do
    # Handle string-keyed or other map shapes
    %{
      "name" => vm[:name] || vm["name"] || "",
      "status" => to_string(vm[:status] || vm["status"] || "unknown"),
      "ip" => vm[:ip] || vm["ip"] || ""
    }
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp parse_int(nil, default), do: default

  defp parse_int(val, default) when is_binary(val) do
    case Integer.parse(val) do
      {n, _} -> n
      :error -> default
    end
  end

  defp parse_int(val, _default) when is_integer(val), do: val
end
