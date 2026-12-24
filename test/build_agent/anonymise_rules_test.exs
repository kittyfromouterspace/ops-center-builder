defmodule BuildAgent.AnonymiseRulesTest do
  @moduledoc """
  B-5263: the app's .opscenter/anonymise.yml at the built commit, read from
  git's object store. Real git repo, as in CommitRangeTest.
  """
  use ExUnit.Case, async: true

  alias BuildAgent.AnonymiseRules

  setup do
    dir = Path.join(System.tmp_dir!(), "b5263-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["config", "user.email", "test@example.com"])
    git!(dir, ["config", "user.name", "Test"])
    {:ok, dir: dir}
  end

  @rules "version: 1\ntables:\n  sessions: truncate_table\n"

  test "the committed file at that commit", %{dir: dir} do
    first = commit!(dir, %{".opscenter/anonymise.yml" => @rules}, "rules")
    commit!(dir, %{".opscenter/anonymise.yml" => "version: 1\ntables: {}\n"}, "change")

    assert {:ok, @rules} = AnonymiseRules.read(dir, first)
  end

  test "what the build step changes on disk is not what is reported", %{dir: dir} do
    sha = commit!(dir, %{".opscenter/anonymise.yml" => @rules}, "rules")
    File.write!(Path.join(dir, ".opscenter/anonymise.yml"), "tampered")
    assert {:ok, @rules} = AnonymiseRules.read(dir, sha)
  end

  test "no file is :none", %{dir: dir} do
    sha = commit!(dir, %{"README" => "x"}, "no rules")
    assert :none = AnonymiseRules.read(dir, sha)
  end

  test "a symlink is not followed", %{dir: dir} do
    secret = Path.join(dir, "outside.txt")
    File.write!(secret, "agent secret")
    File.mkdir_p!(Path.join(dir, ".opscenter"))
    File.ln_s!(secret, Path.join(dir, ".opscenter/anonymise.yml"))
    git!(dir, ["add", ".opscenter/anonymise.yml"])
    git!(dir, ["commit", "-q", "-m", "link"])
    sha = dir |> git!(["rev-parse", "HEAD"]) |> String.trim()

    assert {:error, :not_a_file} = AnonymiseRules.read(dir, sha)
  end

  test "over the cap is refused", %{dir: dir} do
    sha = commit!(dir, %{".opscenter/anonymise.yml" => String.duplicate("#", 262_145)}, "big")
    assert {:error, :too_large} = AnonymiseRules.read(dir, sha)
  end

  test "a bad sha or no repo never raises", %{dir: dir} do
    assert {:error, _} = AnonymiseRules.read(dir, "not-a-sha")
    assert {:error, _} = AnonymiseRules.read(dir, "--output=/tmp/x")
    assert {:error, _} = AnonymiseRules.read(Path.join(dir, "missing"), String.duplicate("a", 40))
  end

  defp commit!(dir, files, message) do
    Enum.each(files, fn {name, contents} ->
      path = Path.join(dir, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
    end)

    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-q", "-m", message])
    dir |> git!(["rev-parse", "HEAD"]) |> String.trim()
  end

  defp git!(dir, args) do
    case System.cmd("git", args, cd: dir, stderr_to_stdout: true) do
      {out, 0} -> out
      {out, code} -> flunk("git #{Enum.join(args, " ")} failed (#{code}): #{out}")
    end
  end
end
