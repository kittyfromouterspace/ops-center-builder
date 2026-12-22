defmodule BuildAgent.SandboxTest do
  use ExUnit.Case, async: true

  alias BuildAgent.Sandbox

  defp spec(overrides \\ []) do
    struct!(
      Sandbox,
      Keyword.merge(
        [
          rw: [
            "/build/app",
            "/build/_build/app",
            "/build/_sandbox/home/app",
            "/build/_sandbox/out/app"
          ],
          ro: ["/root/.asdf", "/build/.mix", "/build/.cargo", "/build/.rustup", "/build/tools"],
          ro_over: ["/build/app/.git"],
          home: "/build/_sandbox/home/app",
          cd: "/build/app",
          env: [{"MIX_ENV", "prod"}, {"PATH", "/usr/bin:/bin"}],
          uid: 10_001,
          gid: 10_001,
          privileged?: true,
          bwrap: "/usr/bin/bwrap",
          setpriv: "/usr/bin/setpriv"
        ],
        overrides
      )
    )
  end

  # Pairs `flag src dst` of a bwrap argv, in order.
  defp binds(argv, flag) do
    argv
    |> Enum.chunk_every(3, 1, :discard)
    |> Enum.filter(fn [f, _, _] -> f == flag end)
    |> Enum.map(fn [_, src, dst] -> {src, dst} end)
  end

  defp parents(path) do
    path
    |> Path.split()
    |> Enum.drop(-1)
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.reject(&(&1 == "/"))
  end

  defp before_sep(argv), do: Enum.take_while(argv, &(&1 != "--"))
  defp after_sep(argv), do: argv |> Enum.drop_while(&(&1 != "--")) |> tl()

  describe "command/3" do
    test "toolchains are read-only; build dirs are the only writable binds" do
      {:ok, {"/usr/bin/bwrap", argv}} = Sandbox.command(spec(), "mix", ["compile"])
      opts = before_sep(argv)

      rw = binds(opts, "--bind")
      assert Enum.sort(rw) == Enum.sort(Enum.map(spec().rw, &{&1, &1}))

      ro = binds(opts, "--ro-bind-try") ++ binds(opts, "--ro-bind")

      for dir <- spec().ro, do: assert({dir, dir} in ro)
      refute Enum.any?(rw, fn {src, _} -> src in spec().ro end)
    end

    test "the checkout's .git is re-bound read-only after the writable checkout" do
      {:ok, {_, argv}} = Sandbox.command(spec(), "mix", ["compile"])
      opts = before_sep(argv)

      rw_at = Enum.find_index(Enum.chunk_every(opts, 2, 1), &(&1 == ["--bind", "/build/app"]))

      ro_at =
        Enum.find_index(
          Enum.chunk_every(opts, 2, 1),
          &(&1 == ["--ro-bind-try", "/build/app/.git"])
        )

      assert rw_at && ro_at && ro_at > rw_at
    end

    test "no agent secrets are mounted: /root, /run/ops, /var/lib/ops, /etc/app.env" do
      {:ok, {_, argv}} = Sandbox.command(spec(), "mix", ["compile"])
      sources = Enum.map(binds(argv, "--bind") ++ binds(argv, "--ro-bind-try"), &elem(&1, 0))

      for forbidden <- [
            "/",
            "/root",
            "/root/.ssh",
            "/run",
            "/run/ops",
            "/var/lib/ops",
            "/etc",
            "/etc/app.env",
            "/build"
          ] do
        refute forbidden in sources, "#{forbidden} must not be visible in the sandbox"
      end
    end

    # B-5160: Alpine's PHP loads its extensions from /etc/phpNN/conf.d; without
    # it Composer stops with "PHP's phar extension is missing".
    test "PHP's config dirs are bound read-only" do
      {:ok, {_, argv}} = Sandbox.command(spec(), "php", ["composer.phar", "install"])
      ro = binds(argv, "--ro-bind-try")

      for v <- ~w(82 83 84 85), do: assert({"/etc/php#{v}", "/etc/php#{v}"} in ro)
    end

    test "every directory bwrap creates for a mount point is world-readable" do
      # bwrap creates missing mount points with the caller's umask. Under the
      # agent's 077, /etc came out 0700, the build user could not read musl's
      # loader config, and every dynamically linked program (bash, ls, mix)
      # failed with "Error loading shared library ...: Permission denied".
      {:ok, {_, argv}} = Sandbox.command(spec(), "mix", ["compile"])
      opts = before_sep(argv)

      dirs =
        opts
        |> Enum.chunk_every(4, 1, :discard)
        |> Enum.filter(&match?(["--perms", "0755", "--dir", _], &1))
        |> Enum.map(&List.last/1)

      first_bind =
        Enum.find_index(opts, &(&1 in ~w(--bind --ro-bind --ro-bind-try)))

      for dest <- Enum.map(binds(opts, "--bind") ++ binds(opts, "--ro-bind-try"), &elem(&1, 1)),
          parent <- parents(dest) do
        assert parent in dirs, "#{parent} (parent of #{dest}) is created without --perms 0755"
        assert Enum.find_index(opts, &(&1 == parent)) < first_bind
      end

      assert "/etc" in dirs and "/root" in dirs
    end

    test "single trusted files are bound read-only at their destination" do
      spec = spec(ro_files: [{"/build/_sandbox/gitconfig", "/etc/gitconfig"}])
      {:ok, {_, argv}} = Sandbox.command(spec, "mix", ["deps.get"])

      assert {"/build/_sandbox/gitconfig", "/etc/gitconfig"} in binds(
               before_sep(argv),
               "--ro-bind"
             )
    end

    test "fresh /proc, /dev, /tmp and private namespaces" do
      {:ok, {_, argv}} = Sandbox.command(spec(), "mix", ["compile"])
      opts = before_sep(argv)

      assert ["--proc", "/proc"] in Enum.chunk_every(opts, 2, 1)
      assert ["--dev", "/dev"] in Enum.chunk_every(opts, 2, 1)
      # Writable for the build uid (sticky, like a real /tmp). A plain --tmpfs
      # is root-owned 0755 under a root bwrap: TMPDIR=/tmp was unwritable and
      # Tailwind's standalone binary could not unpack its native watcher.
      assert ["--perms", "1777", "--tmpfs", "/tmp"] in Enum.chunk_every(opts, 4, 1)

      for flag <-
            ~w(--unshare-pid --unshare-ipc --unshare-uts --die-with-parent --new-session --clearenv) do
        assert flag in opts
      end
    end

    test "as root: setpriv drops to the build uid with no capabilities" do
      {:ok, {_, argv}} = Sandbox.command(spec(), "mix", ["compile"])
      inner = after_sep(argv)

      assert [
               "/usr/bin/setpriv",
               "--reuid=10001",
               "--regid=10001",
               "--clear-groups",
               "--inh-caps=-all",
               "--bounding-set=-all",
               "--no-new-privs",
               "--",
               "mix",
               "compile"
             ] == inner

      # A root bwrap must not create a user namespace: only uid 0 would be
      # mapped and setpriv could not switch to the build uid.
      refute "--unshare-user" in before_sep(argv)
    end

    test "not root: an unprivileged user namespace, no setpriv" do
      {:ok, {_, argv}} = Sandbox.command(spec(privileged?: false), "mix", ["compile"])

      assert "--unshare-user" in before_sep(argv)
      assert after_sep(argv) == ["mix", "compile"]
    end

    test "environment: cleared, then only the given env with sandbox paths" do
      env = [
        {"MIX_ENV", "prod"},
        {"SECRET_UNSET", nil},
        {"HOME", "/root"},
        {"HEX_HOME", "/build/.hex"}
      ]

      {:ok, {_, argv}} = Sandbox.command(spec(env: env), "mix", ["compile"])
      opts = before_sep(argv)

      set = binds(opts, "--setenv") |> Map.new()

      assert set["MIX_ENV"] == "prod"
      assert set["HOME"] == "/build/_sandbox/home/app"
      assert set["HEX_HOME"] == "/build/_sandbox/home/app/.hex"
      assert set["CARGO_HOME"] == "/build/_sandbox/home/app/.cargo"
      assert set["TMPDIR"] == "/tmp"
      refute Map.has_key?(set, "SECRET_UNSET")

      clear_at = Enum.find_index(opts, &(&1 == "--clearenv"))
      first_set = Enum.find_index(opts, &(&1 == "--setenv"))
      assert clear_at < first_set
    end

    test "chdir into the working directory" do
      {:ok, {_, argv}} = Sandbox.command(spec(cd: "/build/app/assets"), "npm", ["ci"])
      assert ["--chdir", "/build/app/assets"] in Enum.chunk_every(before_sep(argv), 2, 1)
    end

    test "a working directory outside the writable binds is refused" do
      assert {:error, msg} = Sandbox.command(spec(cd: "/build"), "mix", ["compile"])
      assert msg =~ "outside the sandbox"

      assert {:error, _} = Sandbox.command(spec(cd: "/build/app-other"), "mix", ["compile"])
      assert {:error, _} = Sandbox.command(spec(cd: "/build/app/../other"), "mix", ["compile"])
    end
  end

  describe "child_env/2" do
    test "drops unsets and points caches at the sandbox home" do
      env = Sandbox.child_env([{"A", "1"}, {"B", nil}, {"HOME", "/root"}], "/h") |> Map.new()

      assert env["A"] == "1"
      refute Map.has_key?(env, "B")
      assert env["HOME"] == "/h"
      assert env["XDG_CACHE_HOME"] == "/h/.cache"
      assert env["COMPOSER_HOME"] == "/h/.composer"
      assert env["npm_config_cache"] == "/h/.npm"
    end
  end

  describe "check/1" do
    test "on + bwrap (+ setpriv as root) is :ok" do
      assert :ok == Sandbox.check(mode: :on, privileged?: true, find: fn _ -> "/usr/bin/x" end)

      assert :ok ==
               Sandbox.check(
                 mode: :on,
                 privileged?: false,
                 find: fn
                   "bwrap" -> "/usr/bin/bwrap"
                   _ -> nil
                 end
               )
    end

    test "on without bwrap refuses (fail closed)" do
      assert {:error, msg} = Sandbox.check(mode: :on, privileged?: false, find: fn _ -> nil end)
      assert msg =~ "bubblewrap"
      assert msg =~ "BUILD_SANDBOX=off"
    end

    test "on as root without setpriv refuses" do
      find = fn
        "bwrap" -> "/usr/bin/bwrap"
        _ -> nil
      end

      assert {:error, msg} = Sandbox.check(mode: :on, privileged?: true, find: find)
      assert msg =~ "setpriv"
    end

    test "off is reported, never silently treated as on" do
      assert :off == Sandbox.check(mode: :off, privileged?: true, find: fn _ -> nil end)
    end
  end

  describe "parse_mode/1" do
    test "on unless explicitly off" do
      assert Sandbox.parse_mode(nil) == :on
      assert Sandbox.parse_mode("") == :on
      assert Sandbox.parse_mode("on") == :on
      assert Sandbox.parse_mode("yes") == :on
      assert Sandbox.parse_mode("off") == :off
      assert Sandbox.parse_mode("OFF") == :off
      assert Sandbox.parse_mode("false") == :off
      assert Sandbox.parse_mode("0") == :off
    end
  end

  describe "collect_output/2" do
    setup do
      dir = Path.join(System.tmp_dir!(), "sandbox-collect-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir}
    end

    test "moves a regular file into place", %{dir: dir} do
      src = Path.join(dir, "out.tar.gz")
      dest = Path.join(dir, "final.tar.gz")
      File.write!(src, "data")

      assert :ok == Sandbox.collect_output(src, dest)
      assert File.read!(dest) == "data"
      refute File.exists?(src)
    end

    test "refuses a symlink (it could point at an agent secret)", %{dir: dir} do
      secret = Path.join(dir, "secret")
      File.write!(secret, "key")
      src = Path.join(dir, "out.tar.gz")
      File.ln_s!(secret, src)

      assert {:error, msg} = Sandbox.collect_output(src, Path.join(dir, "final"))
      assert msg =~ "not a regular file"
      refute File.exists?(Path.join(dir, "final"))
    end

    test "refuses a missing output", %{dir: dir} do
      assert {:error, _} = Sandbox.collect_output(Path.join(dir, "nope"), Path.join(dir, "final"))
    end
  end

  describe "git dependency mirrors" do
    test "accepts https, ssh and scp-style URLs" do
      for url <- [
            "https://github.com/acme/lib.git",
            "git@github.com:acme/lib.git",
            "ssh://git@github.com/acme/lib"
          ] do
        assert Sandbox.valid_git_url?(url), url
      end
    end

    test "rejects other transports and option-like URLs" do
      for url <- [
            "ext::sh -c touch% /tmp/pwned",
            "file:///root/.ssh",
            "/root/repo",
            "-uhelp",
            "--upload-pack=touch /tmp/x",
            "fd::17",
            "https://github.com/acme/lib\n[core]",
            ""
          ] do
        refute Sandbox.valid_git_url?(url), url
      end
    end

    test "mirror path is stable and contained" do
      a = Sandbox.mirror_path("/build/_gitmirror", "git@github.com:acme/lib.git")
      assert a == Sandbox.mirror_path("/build/_gitmirror", "git@github.com:acme/lib.git")
      assert String.starts_with?(a, "/build/_gitmirror/")
      refute a == Sandbox.mirror_path("/build/_gitmirror", "https://github.com/acme/lib.git")
    end

    test "git env rewrites each original URL to its read-only mirror" do
      env =
        Sandbox.git_mirror_env([
          {"git@github.com:acme/lib.git", "/m/aa.git"},
          {"https://github.com/acme/other", "/m/bb.git"}
        ])
        |> Map.new()

      assert env["GIT_CONFIG_COUNT"] == "3"
      assert env["GIT_CONFIG_KEY_0"] == "url.file:///m/aa.git.insteadOf"
      assert env["GIT_CONFIG_VALUE_0"] == "git@github.com:acme/lib.git"
      assert env["GIT_CONFIG_KEY_1"] == "url.file:///m/bb.git.insteadOf"
      assert env["GIT_CONFIG_VALUE_1"] == "https://github.com/acme/other"
      # Mirrors are owned by the trusted side, not the sandbox uid.
      assert env["GIT_CONFIG_KEY_2"] == "safe.directory"
      assert env["GIT_CONFIG_VALUE_2"] == "*"
      # Only file:// (the mirrors) and https for public fetches; no ext::.
      assert env["GIT_ALLOW_PROTOCOL"] == "file:https"
    end
  end

  describe "contained?/2" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "sandbox-contained-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(dir, "root/a/b"))
      File.mkdir_p!(Path.join(dir, "elsewhere"))
      File.ln_s!(Path.join(dir, "elsewhere"), Path.join(dir, "root/link"))
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, root: Path.join(dir, "root")}
    end

    test "true for paths under root reached without symlinks", %{root: root} do
      assert Sandbox.contained?(root, Path.join(root, "a/b"))
      assert Sandbox.contained?(root, Path.join(root, "a/b/not-yet-created"))
      assert Sandbox.contained?(root, root)
    end

    test "false through a symlinked component or outside root", %{root: root} do
      refute Sandbox.contained?(root, Path.join(root, "link/x"))
      refute Sandbox.contained?(root, Path.join(root, "link"))
      refute Sandbox.contained?(root, Path.join(root, "../elsewhere"))
      refute Sandbox.contained?(root, "/etc/passwd")
    end
  end

  describe "safe_write/3" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "sandbox-safewrite-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir}
    end

    test "writes a fresh file", %{dir: dir} do
      assert :ok == Sandbox.safe_write(dir, Path.join(dir, "sub/marker"), "sha")
      assert File.read!(Path.join(dir, "sub/marker")) == "sha"
    end

    test "replaces a planted symlink instead of writing through it", %{dir: dir} do
      victim = Path.join(dir, "victim")
      File.write!(victim, "keep")
      File.ln_s!(victim, Path.join(dir, "marker"))

      assert :ok == Sandbox.safe_write(dir, Path.join(dir, "marker"), "sha")
      assert File.read!(victim) == "keep"
      assert Sandbox.regular_file?(Path.join(dir, "marker"))
    end
  end
end
