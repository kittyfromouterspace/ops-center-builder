defmodule BuildAgent.Sandbox do
  @moduledoc """
  Runs untrusted build steps in a bubblewrap sandbox.

  A build executes code from the repository being built (mix.exs, dependency
  build scripts, npm/composer/python scripts). This module wraps such a
  command in `bwrap` so that it:

    * sees only the system dirs (read-only), the toolchains (read-only) and
      its own writable dirs: the project checkout (with `.git` re-bound
      read-only), the project's `_build` cache, a per-project home and a
      per-build output dir. Never `/root`, `/run/ops`, `/var/lib/ops`,
      `/etc/app.env` or other projects' dirs;
    * runs in fresh pid/ipc/uts namespaces with its own `/proc`, `/dev` and
      tmpfs `/tmp`, so the agent BEAM, its environment and its cookie are not
      reachable through `/proc`;
    * runs as an unprivileged uid: when the agent is root, `setpriv` drops to
      `uid`/`gid` with no capabilities and `no_new_privs`; otherwise an
      unprivileged user namespace is used;
    * gets a cleared environment plus only the given (already allowlisted)
      build env, with HOME and the package-manager caches in its home.

  The network is shared in this stage (registry-only egress is a follow-up,
  see docs/design/build-sandbox.md).

  Mode (`BUILD_SANDBOX`): on by default. When on and `bwrap` (or, as root,
  `setpriv`) is missing, untrusted steps are refused. `BUILD_SANDBOX=off`
  restores the unsandboxed behaviour, with a warning.
  """

  @enforce_keys [:cd, :home]
  defstruct rw: [],
            ro: [],
            ro_over: [],
            ro_files: [],
            home: nil,
            cd: nil,
            env: [],
            uid: 10_001,
            gid: 10_001,
            privileged?: false,
            bwrap: "bwrap",
            setpriv: "setpriv"

  @type t :: %__MODULE__{
          rw: [Path.t()],
          ro: [Path.t()],
          ro_over: [Path.t()],
          ro_files: [{Path.t(), Path.t()}],
          home: Path.t(),
          cd: Path.t(),
          env: [{String.t(), String.t() | nil}],
          uid: non_neg_integer(),
          gid: non_neg_integer(),
          privileged?: boolean(),
          bwrap: String.t(),
          setpriv: String.t()
        }

  # System paths a toolchain needs. Each is bound read-only if it exists.
  # /etc is deliberately not bound as a whole: it holds /etc/app.env on a
  # statically provisioned build VM. /etc/phpNN (B-5160) holds only PHP's
  # php.ini and conf.d, which load its extensions (Composer needs phar).
  @system_ro ~w(/usr /bin /sbin /lib /lib64
                /etc/ssl /etc/ca-certificates /etc/pki /etc/resolv.conf /etc/hosts
                /etc/nsswitch.conf /etc/passwd /etc/group /etc/os-release
                /etc/alpine-release /etc/localtime /etc/protocols /etc/services
                /etc/php82 /etc/php83 /etc/php84 /etc/php85)

  # --- configuration ---------------------------------------------------------

  @doc "Parse `BUILD_SANDBOX`: on unless explicitly off."
  @spec parse_mode(String.t() | nil) :: :on | :off
  def parse_mode(value) do
    case value |> to_string() |> String.trim() |> String.downcase() do
      v when v in ~w(off false 0 no disabled) -> :off
      _ -> :on
    end
  end

  @doc "The configured mode (`:build_agent, :build_sandbox`)."
  @spec mode() :: :on | :off
  def mode, do: Application.get_env(:build_agent, :build_sandbox, :on)

  @doc """
  Whether untrusted steps may run: `:ok` (sandboxed), `:off` (explicitly
  disabled) or `{:error, reason}` (on but unavailable: refuse).

  Options (for tests): `:mode`, `:privileged?`, `:find`.
  """
  @spec check(keyword()) :: :ok | :off | {:error, String.t()}
  def check(opts \\ []) do
    mode = Keyword.get_lazy(opts, :mode, &mode/0)
    privileged? = Keyword.get_lazy(opts, :privileged?, &privileged?/0)
    find = Keyword.get(opts, :find, &System.find_executable/1)

    cond do
      mode == :off ->
        :off

      is_nil(find.("bwrap")) ->
        {:error,
         "build sandbox unavailable: bubblewrap (bwrap) is not installed; refusing to run " <>
           "repository code unsandboxed. Install bubblewrap, or set BUILD_SANDBOX=off " <>
           "to accept running it with the agent's privileges"}

      privileged? and is_nil(find.("setpriv")) ->
        {:error,
         "build sandbox unavailable: setpriv is not installed (needed to drop root); " <>
           "install it, or set BUILD_SANDBOX=off to accept running repository code as root"}

      true ->
        :ok
    end
  end

  @doc "True when the agent runs as root (the sandbox then drops to the build uid)."
  @spec privileged?() :: boolean()
  def privileged? do
    case System.cmd("id", ["-u"], stderr_to_stdout: true) do
      {"0\n", 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  @doc "Configured sandbox uid/gid (`BUILD_SANDBOX_UID`/`GID`)."
  @spec ids() :: {non_neg_integer(), non_neg_integer()}
  def ids do
    {Application.get_env(:build_agent, :build_sandbox_uid, 10_001),
     Application.get_env(:build_agent, :build_sandbox_gid, 10_001)}
  end

  # --- command construction ----------------------------------------------------

  @doc """
  The `{bwrap, argv}` that runs `exe args` inside the sandbox described by
  `spec`. Refuses a working directory outside the writable binds.
  """
  @spec command(t(), String.t(), [String.t()]) ::
          {:ok, {String.t(), [String.t()]}} | {:error, String.t()}
  def command(%__MODULE__{} = spec, exe, args) do
    cd = Path.expand(spec.cd)

    if Enum.any?(spec.rw, &inside?(cd, &1)) do
      {:ok, {spec.bwrap, options(spec, cd) ++ ["--"] ++ inner(spec, exe, args)}}
    else
      {:error, "working directory #{spec.cd} is outside the sandbox's writable dirs"}
    end
  end

  defp options(spec, cd) do
    namespaces =
      ~w(--die-with-parent --new-session --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try)

    # A root bwrap must not create a user namespace: only uid 0 would be
    # mapped inside it, and setpriv could not switch to the build uid.
    user = if spec.privileged?, do: [], else: ["--unshare-user"]

    system = Enum.flat_map(@system_ro, &["--ro-bind-try", &1, &1])
    # /tmp sticky and world-writable: a plain --tmpfs is root-owned 0755 under
    # a root bwrap, and the build uid could not write to its TMPDIR.
    fresh = ~w(--proc /proc --dev /dev --perms 1777 --tmpfs /tmp)
    ro = Enum.flat_map(spec.ro, &["--ro-bind-try", &1, &1])
    rw = Enum.flat_map(spec.rw, &["--bind", &1, &1])
    # After the writable binds, so they shadow paths inside them (.git).
    ro_over = Enum.flat_map(spec.ro_over, &["--ro-bind-try", &1, &1])

    env =
      spec.env
      |> child_env(spec.home)
      |> Enum.flat_map(fn {k, v} -> ["--setenv", k, v] end)

    # Trusted single files, bound by source -> destination (the git config).
    files = Enum.flat_map(spec.ro_files, fn {src, dest} -> ["--ro-bind", src, dest] end)

    dirs =
      mount_point_parents(
        @system_ro ++ spec.ro ++ spec.rw ++ spec.ro_over ++ Enum.map(spec.ro_files, &elem(&1, 1))
      )

    namespaces ++
      user ++
      dirs ++
      system ++ files ++ fresh ++ ro ++ rw ++ ro_over ++ ["--clearenv"] ++ env ++ ["--chdir", cd]
  end

  # bwrap creates missing parents of a mount point with the caller's umask. The
  # agent runs under 077, so /etc (for the single-file binds) and /root came out
  # 0700: the build user could not read musl's loader config, and every
  # dynamically linked program failed with "Error loading shared library ...:
  # Permission denied". Create them world-readable first. They are empty
  # directories on the sandbox's own tmpfs root, so this exposes nothing.
  defp mount_point_parents(paths) do
    paths
    |> Enum.flat_map(fn path ->
      path |> Path.split() |> Enum.drop(-1) |> Enum.scan(&Path.join(&2, &1))
    end)
    |> Enum.reject(&(&1 == "/"))
    |> Enum.uniq()
    |> Enum.sort_by(&{length(Path.split(&1)), &1})
    |> Enum.flat_map(&["--perms", "0755", "--dir", &1])
  end

  defp inner(%{privileged?: true} = spec, exe, args) do
    [
      spec.setpriv,
      "--reuid=#{spec.uid}",
      "--regid=#{spec.gid}",
      "--clear-groups",
      "--inh-caps=-all",
      "--bounding-set=-all",
      "--no-new-privs",
      "--",
      exe | args
    ]
  end

  defp inner(_spec, exe, args), do: [exe | args]

  defp inside?(path, dir) do
    dir = Path.expand(dir)
    path == dir or String.starts_with?(path, dir <> "/")
  end

  @doc """
  The environment the sandboxed process gets: `env` without unset entries,
  with HOME, TMPDIR and the package-manager caches in the sandbox `home`.
  """
  @spec child_env([{String.t(), String.t() | nil}], Path.t()) :: [{String.t(), String.t()}]
  def child_env(env, home) do
    overrides = [
      {"HOME", home},
      {"TMPDIR", "/tmp"},
      {"HEX_HOME", Path.join(home, ".hex")},
      {"CARGO_HOME", Path.join(home, ".cargo")},
      {"XDG_CACHE_HOME", Path.join(home, ".cache")},
      {"COMPOSER_HOME", Path.join(home, ".composer")},
      {"npm_config_cache", Path.join(home, ".npm")},
      {"UV_CACHE_DIR", Path.join(home, ".cache/uv")}
    ]

    names = MapSet.new(overrides, &elem(&1, 0))

    kept =
      for {k, v} <- env, not is_nil(v), not MapSet.member?(names, k), do: {k, to_string(v)}

    kept ++ overrides
  end

  # --- running -----------------------------------------------------------------

  @doc """
  Run `exe args` in the sandbox. Returns `{output, exit_status}` (stderr
  merged) or `{:error, reason}` when the command cannot be built or spawned.
  """
  @spec run(t(), String.t(), [String.t()]) ::
          {String.t(), non_neg_integer()} | {:error, String.t()}
  def run(%__MODULE__{} = spec, exe, args) do
    with {:ok, {bwrap, argv}} <- command(spec, exe, args) do
      # bwrap itself gets an empty-ish environment; --clearenv + --setenv
      # define the child's.
      parent_unsets = for {k, _} <- System.get_env(), k != "PATH", do: {k, nil}

      try do
        System.cmd(bwrap, argv, env: parent_unsets, stderr_to_stdout: true)
      rescue
        e in ErlangError -> {:error, "bwrap could not be executed: #{Exception.message(e)}"}
      end
    end
  end

  @doc """
  Prepare the writable dirs for the build uid (root agent only): create them,
  hand them to `uid:gid`, and give the checkout's `.git` back to root so the
  sandbox cannot plant git config the trusted side would later execute.
  Symlinks are never followed.
  """
  @spec prepare(t()) :: :ok | {:error, String.t()}
  def prepare(%__MODULE__{} = spec) do
    Enum.each(spec.rw, &File.mkdir_p!/1)

    if spec.privileged? do
      owner = "#{spec.uid}:#{spec.gid}"

      with :ok <- chown(["-R", "-P", "-h", owner | spec.rw]) do
        case Enum.filter(spec.ro_over, &File.dir?/1) do
          [] -> :ok
          dirs -> chown(["-R", "-P", "-h", "0:0" | dirs])
        end
      end
    else
      :ok
    end
  end

  defp chown(args) do
    case System.cmd("chown", args, stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {out, code} ->
        {:error, "sandbox: chown failed (exit #{code}): #{String.slice(out, -300, 300)}"}
    end
  rescue
    e in ErlangError -> {:error, "sandbox: chown could not be executed: #{Exception.message(e)}"}
  end

  # --- outputs -------------------------------------------------------------------

  @doc "True when `path` itself is a regular file (a symlink is not)."
  @spec regular_file?(Path.t()) :: boolean()
  def regular_file?(path) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  @doc """
  Move a file the sandbox wrote into its trusted destination. Refuses
  anything that is not a regular file: a symlink could point at an agent
  secret, which would then ship inside an artifact.
  """
  @spec collect_output(Path.t(), Path.t()) :: :ok | {:error, String.t()}
  def collect_output(src, dest) do
    if regular_file?(src) do
      File.mkdir_p!(Path.dirname(dest))
      File.rm(dest)

      case File.rename(src, dest) do
        :ok ->
          :ok

        {:error, :exdev} ->
          with :ok <- File.cp(src, dest), do: File.rm(src)

        {:error, reason} ->
          {:error, "sandbox output #{src}: #{inspect(reason)}"}
      end
    else
      {:error, "sandbox output #{src} is not a regular file; refusing to collect it"}
    end
  end

  @doc """
  True when `path` is `root` or below it and no existing component between
  them is a symlink. The agent checks this before deleting or writing in a
  sandbox-writable tree, where the build could have planted a symlink to
  redirect the operation at another project's or the agent's files.
  """
  @spec contained?(Path.t(), Path.t()) :: boolean()
  def contained?(root, path) do
    root = Path.expand(root)
    path = Path.expand(path)

    cond do
      path == root ->
        not symlink?(root)

      String.starts_with?(path, root <> "/") ->
        path
        |> Path.relative_to(root)
        |> Path.split()
        |> Enum.scan(root, &Path.join(&2, &1))
        |> Enum.all?(&(not symlink?(&1)))

      true ->
        false
    end
  end

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  @doc """
  Write `content` to `path` inside the sandbox-writable `root` without
  following a planted symlink: refuses symlinked parents, replaces whatever
  is at `path` and creates the file exclusively.
  """
  @spec safe_write(Path.t(), Path.t(), iodata()) :: :ok | {:error, term()}
  def safe_write(root, path, content) do
    if contained?(root, Path.dirname(path)) do
      with :ok <- File.mkdir_p(Path.dirname(path)),
           true <- contained?(root, Path.dirname(path)) || {:error, :symlink_in_path} do
        _ = File.rm(path)
        File.write(path, content, [:exclusive])
      end
    else
      {:error, :symlink_in_path}
    end
  end

  # --- git dependency mirrors ----------------------------------------------------

  @doc """
  True for git URLs the trusted side may fetch on behalf of a build: https,
  ssh and scp-style `user@host:path`. Rejects every other transport
  (`ext::`, `file://`, local paths) and anything option-like or multi-line.
  """
  @spec valid_git_url?(String.t()) :: boolean()
  def valid_git_url?(url) when is_binary(url) do
    Regex.match?(~r{\A(https://|ssh://[\w.-]+@)[\w.-]+(:\d+)?/[\w./~-]+\z}, url) or
      Regex.match?(~r{\A[\w.-]+@[\w.-]+:[\w./~-]+\z}, url)
  end

  def valid_git_url?(_), do: false

  @doc "Bare-mirror path for a git URL under `root` (stable, contained)."
  @spec mirror_path(Path.t(), String.t()) :: Path.t()
  def mirror_path(root, url) do
    hash = :crypto.hash(:sha256, url) |> Base.encode16(case: :lower) |> binary_part(0, 32)
    Path.join(root, hash <> ".git")
  end

  @doc """
  Git environment for the sandbox: each dependency URL is rewritten to its
  read-only bare mirror; only `file` (mirrors) and `https` transports.
  """
  @spec git_mirror_env([{String.t(), Path.t()}]) :: [{String.t(), String.t()}]
  def git_mirror_env(mirrors) do
    pairs =
      Enum.map(mirrors, fn {url, path} -> {"url.file://#{path}.insteadOf", url} end) ++
        [{"safe.directory", "*"}]

    indexed =
      pairs
      |> Enum.with_index()
      |> Enum.flat_map(fn {{k, v}, i} ->
        [{"GIT_CONFIG_KEY_#{i}", k}, {"GIT_CONFIG_VALUE_#{i}", v}]
      end)

    [{"GIT_CONFIG_COUNT", Integer.to_string(length(pairs))} | indexed] ++
      [{"GIT_ALLOW_PROTOCOL", "file:https"}]
  end
end
