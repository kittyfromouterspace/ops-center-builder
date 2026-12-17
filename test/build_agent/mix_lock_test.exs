defmodule BuildAgent.MixLockTest do
  use ExUnit.Case, async: true

  alias BuildAgent.MixLock

  @real_lock ~S"""
  %{
    "cowlib": {:hex, :cowlib, "2.13.0", "db8f7505d8332d98ef50a3ef34b34c1afddec7506e4ee4dd4a3a266285d282ca", [:make, :rebar3], [], "hexpm", "e1e1284dc3fc030a64b1ad0d8382ae7e99da46c3246b815318a4b33acc", "1c3"},
    "jason": {:hex, :jason, "1.4.4", "b9226785a9aa77b6857ca22832cffa5d5011a667207eb2a0ad56adb5db443b8a", [:mix], [{:decimal, "~> 1.0 or ~> 2.0", [hex: :decimal, repo: "hexpm", optional: true]}], "hexpm", "c5eb0cab91f094599f94d55bc63409236a8ec69a21a67814529e8d5f6cc90b3b"},
    "local_dep": {:path, "../local_dep"},
    "git_dep": {:git, "https://example.com/org/git_dep.git", "0123456789abcdef0123456789abcdef01234567", []},
  }
  """

  test "parses a real-shaped mix.lock into a map" do
    assert {:ok, lock} = MixLock.parse(@real_lock)
    assert {:hex, :jason, "1.4.4", _, [:mix], [{:decimal, _, opts}], "hexpm", _} = lock[:jason]
    assert opts[:optional] == true
    assert lock[:local_dep] == {:path, "../local_dep"}
    assert map_size(lock) == 4
  end

  test "does not execute code embedded in the lockfile" do
    marker =
      Path.join(System.tmp_dir!(), "mix_lock_pwn_#{System.unique_integer([:positive])}")

    malicious = ~s|%{"x": {:hex, :x, File.write!("#{marker}", "owned"), "h", [], [], "hexpm"}}|

    assert {:error, :not_a_literal} = MixLock.parse(malicious)
    refute File.exists?(marker)
  end

  test "rejects function calls, variables and module attributes at any depth" do
    for bad <- [
          ~s|System.cmd("id", [])|,
          ~s|%{"a": {:hex, :a, x}}|,
          ~s|%{"a": [@attr]}|,
          ~s|%{"a": fn -> :ok end}|,
          ~s|%{"a": {:hex, :a, "1" <> "2"}}|
        ] do
      assert {:error, :not_a_literal} = MixLock.parse(bad), "accepted: #{bad}"
    end
  end

  test "rejects a non-map top level and syntax errors" do
    assert {:error, :not_a_map} = MixLock.parse(~s|[1, 2]|)
    assert {:error, {:syntax, _}} = MixLock.parse(~s|%{"a": |)
  end

  test "read/1 returns nil-safe errors for missing files" do
    assert {:error, :enoent} = MixLock.read("/nonexistent/dir")
  end

  test "no module in lib/ evaluates code at runtime" do
    offenders =
      Path.wildcard("lib/**/*.ex")
      |> Enum.filter(fn path ->
        path
        |> File.read!()
        |> String.split("\n")
        |> Enum.reject(&String.match?(&1, ~r/^\s*#|^\s*(input|`|\w+ \(`)/))
        |> Enum.any?(&String.match?(&1, ~r/\bCode\.eval_(string|quoted|file)\(/))
      end)

    assert offenders == [], "Code.eval_* found in: #{inspect(offenders)}"
  end
end
