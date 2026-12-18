defmodule BuildAgent.SandboxIntegrationTest do
  # Runs a tiny "build" inside a real bubblewrap sandbox. Excluded when bwrap
  # is not installed (see test_helper.exs): `mix test --include bwrap` on a
  # machine without bwrap fails loudly instead of passing vacuously.
  use ExUnit.Case, async: false

  alias BuildAgent.Sandbox

  @moduletag :bwrap

  setup do
    root = Path.join(System.tmp_dir!(), "sandbox-it-#{System.unique_integer([:positive])}")
    dirs = for d <- ~w(app home out toolchain agent), into: %{}, do: {d, Path.join(root, d)}
    Enum.each(dirs, fn {_, d} -> File.mkdir_p!(d) end)

    File.write!(Path.join(dirs["agent"], "deploy_key"), "PLANTED-FILE-SECRET")
    File.write!(Path.join(dirs["toolchain"], "tool"), "original")

    on_exit(fn -> File.rm_rf!(root) end)

    spec = %Sandbox{
      rw: [dirs["app"], dirs["home"], dirs["out"]],
      ro: [dirs["toolchain"]],
      ro_over: [],
      home: dirs["home"],
      cd: dirs["app"],
      # The pipeline unsets everything inherited outside the allowlist; the
      # sandbox additionally clears whatever bwrap itself inherited.
      env: [{"PATH", "/usr/bin:/bin"}, {"BUILD_SECRET_FOR_PROJECT", "own"}],
      uid: 10_001,
      gid: 10_001,
      privileged?: false,
      bwrap: System.find_executable("bwrap"),
      setpriv: System.find_executable("setpriv")
    }

    {:ok, dirs: dirs, spec: spec}
  end

  defp sh(spec, script), do: Sandbox.run(spec, "/bin/sh", ["-c", script])

  test "cannot read a planted secret file outside its binds", %{dirs: dirs, spec: spec} do
    {out, status} = sh(spec, "cat #{dirs["agent"]}/deploy_key")

    assert status != 0
    refute out =~ "PLANTED-FILE-SECRET"
  end

  test "cannot see the agent's environment", %{spec: spec} do
    System.put_env("PLANTED_AGENT_TOKEN", "PLANTED-ENV-SECRET")
    on_exit(fn -> System.delete_env("PLANTED_AGENT_TOKEN") end)

    {out, 0} = sh(spec, "env; cat /proc/1/environ 2>/dev/null | tr '\\0' '\\n'")

    refute out =~ "PLANTED-ENV-SECRET"
    assert out =~ "BUILD_SECRET_FOR_PROJECT=own"
  end

  test "cannot write the read-only toolchain", %{dirs: dirs, spec: spec} do
    {_out, status} = sh(spec, "echo poisoned > #{dirs["toolchain"]}/tool")

    assert status != 0
    assert File.read!(Path.join(dirs["toolchain"], "tool")) == "original"

    {_out, status} = sh(spec, "touch #{dirs["toolchain"]}/new")
    assert status != 0
    refute File.exists?(Path.join(dirs["toolchain"], "new"))
  end

  test "can read the toolchain and write its build, home and output dirs", %{
    dirs: dirs,
    spec: spec
  } do
    script = """
    set -e
    cat #{dirs["toolchain"]}/tool
    echo built > #{dirs["app"]}/artifact
    echo cache > "$HOME/cache"
    echo tarball > #{dirs["out"]}/out.tar.gz
    pwd
    """

    {out, 0} = sh(spec, script)

    assert out =~ "original"
    assert out =~ dirs["app"]
    assert File.read!(Path.join(dirs["app"], "artifact")) == "built\n"
    assert File.read!(Path.join(dirs["home"], "cache")) == "cache\n"

    assert :ok ==
             Sandbox.collect_output(
               Path.join(dirs["out"], "out.tar.gz"),
               Path.join(dirs["agent"], "final.tar.gz")
             )
  end

  test "an output symlinked at an agent file is refused on collection", %{dirs: dirs, spec: spec} do
    {_, 0} = sh(spec, "ln -s #{dirs["agent"]}/deploy_key #{dirs["out"]}/out.tar.gz")

    assert {:error, _} =
             Sandbox.collect_output(
               Path.join(dirs["out"], "out.tar.gz"),
               Path.join(dirs["agent"], "final")
             )
  end

  test "processes do not outlive the sandbox and see a private pid namespace", %{spec: spec} do
    {out, 0} = sh(spec, "ls /proc | grep -c '^[0-9]'")
    {count, _} = Integer.parse(String.trim(out))
    assert count < 10
  end

  # The root-agent path (setpriv inside bwrap) without real root: a user
  # namespace with root mapped and subordinate ids (`unshare --map-auto`).
  # Skipped where newuidmap/subuid are not set up.
  test "as root: drops to the build uid without capabilities", %{dirs: dirs, spec: spec} do
    # The probe must chown into the build uid: some runners (GitHub Actions)
    # allow --map-auto but their subordinate range does not cover 10001.
    probe =
      System.cmd(
        "unshare",
        ["--map-root-user", "--map-auto", "chown", "10001:10001", dirs["home"]],
        stderr_to_stdout: true
      )

    if match?({_, 0}, probe) and spec.setpriv do
      spec = %{spec | privileged?: true}

      {:ok, {bwrap, argv}} =
        Sandbox.command(spec, "/bin/sh", [
          "-c",
          "id -u; grep CapEff /proc/self/status; echo x > #{dirs["toolchain"]}/tool || echo ro"
        ])

      chown = "chown -R 10001:10001 #{Enum.join(spec.rw, " ")}"
      script = chown <> " && exec \"$0\" \"$@\""

      {out, 0} =
        System.cmd("unshare", ["--map-root-user", "--map-auto", "sh", "-c", script, bwrap | argv],
          stderr_to_stdout: true
        )

      assert out =~ ~r/^10001$/m
      assert out =~ ~r/CapEff:\s+0+$/m
      assert out =~ "ro"
      assert File.read!(Path.join(dirs["toolchain"], "tool")) == "original"
    else
      IO.puts("skipped root-path sandbox test: unshare --map-auto unavailable")
    end
  end
end
