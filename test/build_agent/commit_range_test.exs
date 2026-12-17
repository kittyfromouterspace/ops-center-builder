defmodule BuildAgent.CommitRangeTest do
  @moduledoc """
  B-738. These run against a REAL git repository in tmp rather than a mock,
  because the behaviour under test *is* git's range semantics — a mock would
  only assert that we can restate our own assumptions.
  """
  use ExUnit.Case, async: true

  alias BuildAgent.CommitRange

  setup do
    dir = Path.join(System.tmp_dir!(), "b738-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["config", "user.email", "test@example.com"])
    git!(dir, ["config", "user.name", "Test"])

    {:ok, dir: dir}
  end

  describe "compute/3 — the happy paths" do
    test "a single-commit range records count 1 and that commit's paths", %{dir: dir} do
      base = commit!(dir, %{"a.txt" => "1"}, "base")
      head = commit!(dir, %{"b.txt" => "1"}, "second")

      assert %{source_ref_from: ^base, commit_count: 1, changed_paths: ["b.txt"]} =
               CommitRange.compute(dir, base, head)
    end

    test "a batched 3-commit range covers ALL three commits' paths, not just the last" do
      # This is the regression that matters: the pre-B-738 code diffed
      # `<head>~1..<head>`, so it saw only `d.txt` and silently under-reported
      # both the blast radius and the changed-path set.
      dir = new_repo()
      base = commit!(dir, %{"a.txt" => "1"}, "base")
      commit!(dir, %{"b.txt" => "1"}, "one")
      commit!(dir, %{"c.txt" => "1"}, "two")
      head = commit!(dir, %{"d.txt" => "1"}, "three")

      result = CommitRange.compute(dir, base, head)

      assert result.commit_count == 3
      assert Enum.sort(result.changed_paths) == ["b.txt", "c.txt", "d.txt"]

      # And the recorded range reproduces exactly those commits.
      {log, 0} = System.cmd("git", ["log", "--format=%s", "#{base}..#{head}"], cd: dir)
      assert Enum.sort(String.split(log, "\n", trim: true)) == ["one", "three", "two"]
    end

    test "a file modified in several commits in the range appears once", %{dir: dir} do
      base = commit!(dir, %{"a.txt" => "1"}, "base")
      commit!(dir, %{"a.txt" => "2"}, "edit")
      head = commit!(dir, %{"a.txt" => "3"}, "edit again")

      assert %{commit_count: 2, changed_paths: ["a.txt"]} = CommitRange.compute(dir, base, head)
    end
  end

  describe "compute/3 — the nil contract (unknown must never read as empty)" do
    test "a nil base is unknown, NOT an empty range", %{dir: dir} do
      head = commit!(dir, %{"a.txt" => "1"}, "base")

      assert %{source_ref_from: nil, commit_count: nil, changed_paths: nil} =
               CommitRange.compute(dir, nil, head)
    end

    test "a blank base is unknown", %{dir: dir} do
      head = commit!(dir, %{"a.txt" => "1"}, "base")
      assert %{commit_count: nil, changed_paths: nil} = CommitRange.compute(dir, "", head)
    end

    test "a base absent from the checkout (force-push/GC) is unknown, not a crash", %{dir: dir} do
      head = commit!(dir, %{"a.txt" => "1"}, "base")
      missing = String.duplicate("a", 40)

      assert %{source_ref_from: nil, commit_count: nil, changed_paths: nil} =
               CommitRange.compute(dir, missing, head)
    end

    test "a nonexistent project_dir is unknown, not a crash" do
      assert %{commit_count: nil, changed_paths: nil} =
               CommitRange.compute("/nonexistent/b738", String.duplicate("a", 40), "HEAD")
    end

    test "same SHA is a KNOWN empty range — count 0, paths [], base recorded", %{dir: dir} do
      sha = commit!(dir, %{"a.txt" => "1"}, "base")

      assert %{source_ref_from: ^sha, commit_count: 0, changed_paths: []} =
               CommitRange.compute(dir, sha, sha)
    end

    test "0 and nil are distinguishable, which is the whole point", %{dir: dir} do
      sha = commit!(dir, %{"a.txt" => "1"}, "base")

      empty = CommitRange.compute(dir, sha, sha)
      unknown = CommitRange.compute(dir, nil, sha)

      assert empty.commit_count == 0
      assert unknown.commit_count == nil
      refute empty.commit_count == unknown.commit_count
    end
  end

  describe "resolve/3 — base precedence" do
    test "prefers the previous ready artifact over the cache marker", %{dir: dir} do
      ready = commit!(dir, %{"a.txt" => "1"}, "ready")
      marker = commit!(dir, %{"b.txt" => "1"}, "marker")
      head = commit!(dir, %{"c.txt" => "1"}, "head")

      assert %{source_ref_from: ^ready, commit_count: 2} =
               CommitRange.resolve(dir, head, previous_ready_sha: ready, last_built_sha: marker)
    end

    test "falls back to the cache marker when no ready artifact exists", %{dir: dir} do
      marker = commit!(dir, %{"a.txt" => "1"}, "marker")
      head = commit!(dir, %{"b.txt" => "1"}, "head")

      assert %{source_ref_from: ^marker, commit_count: 1} =
               CommitRange.resolve(dir, head, previous_ready_sha: nil, last_built_sha: marker)
    end

    test "blank candidates are skipped rather than used as a base", %{dir: dir} do
      marker = commit!(dir, %{"a.txt" => "1"}, "marker")
      head = commit!(dir, %{"b.txt" => "1"}, "head")

      assert %{source_ref_from: ^marker} =
               CommitRange.resolve(dir, head, previous_ready_sha: "  ", last_built_sha: marker)
    end

    test "no candidates at all is unknown", %{dir: dir} do
      head = commit!(dir, %{"a.txt" => "1"}, "head")
      assert %{source_ref_from: nil, commit_count: nil} = CommitRange.resolve(dir, head)
    end
  end

  describe "changed_paths_or_all/1 — the cache-layer contract" do
    test "unknown degrades to :all (conservative, preserves pre-B-738 fail-safe)" do
      assert CommitRange.changed_paths_or_all(CommitRange.unknown()) == :all
    end

    test "a known empty range is [], NOT :all" do
      # A rebuild of the same SHA genuinely changed nothing; forcing :all here
      # would throw away the cache for no reason.
      range = %{source_ref_from: "abc", commit_count: 0, changed_paths: [], truncated?: false}
      assert CommitRange.changed_paths_or_all(range) == []
    end

    test "a truncated list degrades to :all — a partial list must not gate a cache decision" do
      range = %{
        source_ref_from: "abc",
        commit_count: 900,
        changed_paths: ["a.txt"],
        truncated?: true
      }

      assert CommitRange.changed_paths_or_all(range) == :all
    end

    test "a normal list passes through" do
      range = %{
        source_ref_from: "abc",
        commit_count: 1,
        changed_paths: ["a.txt"],
        truncated?: false
      }

      assert CommitRange.changed_paths_or_all(range) == ["a.txt"]
    end
  end

  describe "cap" do
    test "caps the path list and flags truncation", %{dir: dir} do
      base = commit!(dir, %{"seed.txt" => "1"}, "base")
      files = Map.new(1..600, fn n -> {"f#{n}.txt", "x"} end)
      head = commit!(dir, files, "many")

      result = CommitRange.compute(dir, base, head)

      assert result.commit_count == 1
      assert length(result.changed_paths) == 500
      assert result.truncated?
      assert CommitRange.changed_paths_or_all(result) == :all
    end
  end

  # --- helpers ---

  defp new_repo do
    dir = Path.join(System.tmp_dir!(), "b738-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["config", "user.email", "test@example.com"])
    git!(dir, ["config", "user.name", "Test"])
    dir
  end

  describe "tickets (B-2021)" do
    test "collects the Ticket: trailers of every commit in the range, unique and sorted", %{
      dir: dir
    } do
      # Arrange
      base = commit!(dir, %{"a.txt" => "1"}, "base\n\nTicket: B-1")
      commit!(dir, %{"b.txt" => "1"}, "fix: one\n\nTicket: B-2016\nCo-Authored-By: X <x@y>")
      commit!(dir, %{"c.txt" => "1"}, "chore: two\n\nTicket: none")
      head = commit!(dir, %{"d.txt" => "1"}, "feat: three\n\nTicket: B-2016, b-20\nTicket: B-3")

      # Act
      result = CommitRange.compute(dir, base, head)

      # Assert: base's B-1 is outside the range; none/duplicates dropped
      assert result.tickets == ["B-3", "B-20", "B-2016"]
    end

    test "a known range with no ticketed commits is [], an unknown range nil", %{dir: dir} do
      base = commit!(dir, %{"a.txt" => "1"}, "base")
      head = commit!(dir, %{"b.txt" => "1"}, "untracked change")

      assert CommitRange.compute(dir, base, head).tickets == []
      assert CommitRange.compute(dir, head, head).tickets == []
      assert CommitRange.compute(dir, nil, head).tickets == nil
    end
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
