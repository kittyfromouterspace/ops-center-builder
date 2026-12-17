defmodule BuildAgent.VerifyReleaseTest do
  @moduledoc "B-137: release post-condition — no app bundled that isn't in the resolved dep tree."
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  describe "app_name_from_lib_dir/1" do
    test "strips the version suffix to recover the app name" do
      assert BuildPipeline.app_name_from_lib_dir("bandit-1.5.7") == "bandit"

      assert BuildPipeline.app_name_from_lib_dir("phoenix_live_view-1.1.25") ==
               "phoenix_live_view"

      assert BuildPipeline.app_name_from_lib_dir("ops_center_runtime-0.1.0") ==
               "ops_center_runtime"
    end

    test "a bare app name (no version) is taken as-is" do
      assert BuildPipeline.app_name_from_lib_dir("stdlib") == "stdlib"
    end
  end

  describe "release_integrity_findings/1 (the 2026-06-09 ENOSPC wedge)" do
    setup do
      root = Path.join(System.tmp_dir!(), "rel_#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "erts-16.4/bin"))
      File.mkdir_p!(Path.join(root, "lib/build_agent-0.1.0/ebin"))
      on_exit(fn -> File.rm_rf(root) end)
      {:ok, root: root}
    end

    test "a healthy release (non-zero emulator + beams) yields no findings", %{root: root} do
      File.write!(Path.join(root, "erts-16.4/bin/beam.smp"), :binary.copy("x", 4096))
      File.write!(Path.join(root, "lib/build_agent-0.1.0/ebin/Elixir.BuildAgent.beam"), "BEAM")

      assert BuildPipeline.release_integrity_findings(root) == []
    end

    test "a 0-byte beam.smp (truncated/ENOSPC) is flagged", %{root: root} do
      File.write!(Path.join(root, "erts-16.4/bin/beam.smp"), "")
      File.write!(Path.join(root, "lib/build_agent-0.1.0/ebin/Elixir.BuildAgent.beam"), "BEAM")

      findings = BuildPipeline.release_integrity_findings(root)
      assert Enum.any?(findings, &String.contains?(&1, "0-byte erts emulator"))
    end

    test "0-byte .beam files (truncated release) are flagged", %{root: root} do
      File.write!(Path.join(root, "erts-16.4/bin/beam.smp"), :binary.copy("x", 4096))
      File.write!(Path.join(root, "lib/build_agent-0.1.0/ebin/Elixir.BuildAgent.beam"), "")

      findings = BuildPipeline.release_integrity_findings(root)
      assert Enum.any?(findings, &String.contains?(&1, "0 bytes"))
    end

    test "a missing erts emulator entirely is flagged", %{root: root} do
      File.write!(Path.join(root, "lib/build_agent-0.1.0/ebin/Elixir.BuildAgent.beam"), "BEAM")

      findings = BuildPipeline.release_integrity_findings(root)
      assert Enum.any?(findings, &String.contains?(&1, "erts emulator missing"))
    end
  end

  describe "unexpected_release_apps/2" do
    test "a consistent release (every app justified) yields no findings" do
      release = ~w(build_agent kernel stdlib elixir jason ops_center_runtime)
      allowed = ~w(kernel stdlib elixir crypto jason ops_center_runtime build_agent finch)

      assert BuildPipeline.unexpected_release_apps(release, allowed) == []
    end

    test "a dep removed from mix.exs but leaked into the release is flagged (the 2026-06-09 wedge)" do
      # bandit/plug/thousand_island were removed from mix.exs (ca15b08) but a
      # stale _build cache packaged them into the release.
      release = ~w(build_agent kernel stdlib elixir bandit plug thousand_island)
      allowed = ~w(kernel stdlib elixir build_agent)

      assert BuildPipeline.unexpected_release_apps(release, allowed) ==
               ~w(bandit plug thousand_island)
    end

    test "is order-insensitive and de-duplicates" do
      release = ~w(stdlib stdlib bandit kernel)
      allowed = ~w(kernel stdlib)

      assert BuildPipeline.unexpected_release_apps(release, allowed) == ~w(bandit)
    end
  end

  describe "prune_release_app_dirs/2 (B-144)" do
    setup do
      rel_base = Path.join(System.tmp_dir!(), "relbase_#{System.unique_integer([:positive])}")
      lib = Path.join([rel_base, "big_app", "lib"])
      # Observed shape: Bandit (kept) + stale Cowboy/Ranch (dropped).
      for app <- ~w(bandit-1.11.1 cowboy-2.15.0 cowboy_telemetry-0.4.0 cowlib-2.16.1
                    plug_cowboy-2.8.1 ranch-2.2.0 thousand_island-1.5.0) do
        File.mkdir_p!(Path.join([lib, app, "ebin"]))
        File.write!(Path.join([lib, app, "ebin", "x.beam"]), "BEAM")
      end

      on_exit(fn -> File.rm_rf(rel_base) end)
      {:ok, rel_base: rel_base, lib: lib}
    end

    test "removes only the stale app dirs, keeps the dep tree", %{rel_base: rel_base, lib: lib} do
      unexpected = ~w(cowboy cowboy_telemetry cowlib plug_cowboy ranch)

      removed = BuildPipeline.prune_release_app_dirs(rel_base, unexpected)

      assert length(removed) == 5

      remaining =
        Path.wildcard(Path.join(lib, "*"))
        |> Enum.map(&BuildPipeline.app_name_from_lib_dir(Path.basename(&1)))
        |> Enum.sort()

      assert remaining == ~w(bandit thousand_island)
      refute File.exists?(Path.join(lib, "cowboy-2.15.0"))
      assert File.exists?(Path.join(lib, "bandit-1.11.1"))
    end

    test "is a no-op when nothing is stale", %{rel_base: rel_base, lib: lib} do
      assert BuildPipeline.prune_release_app_dirs(rel_base, []) == []
      assert File.exists?(Path.join(lib, "cowboy-2.15.0"))
    end
  end
end
