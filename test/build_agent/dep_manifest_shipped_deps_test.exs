defmodule BuildAgent.DepManifestShippedDepsTest do
  @moduledoc """
  B-1540 — the manifest must report what SHIPS, not what is locked.

  `mix.lock` is a flat map of every resolved dependency across every environment
  and records no `only:` information, so a test-only dependency reached the
  vulnerability scanner as production exposure. `build_agent/cowlib@2.20.0` sat
  on the board for 65 consecutive evaluations on exactly this: B-1429 had already
  established that build_agent's cowboy comes solely from
  `{:bypass, "~> 2.1", only: :test}` and never ships in the release.

  The release's own `lib/` directory is the answer — it is what `mix release`
  assembled, and it names each app's version in the directory name.
  """
  use ExUnit.Case, async: true

  alias BuildAgent.DepManifest

  defp with_release(apps, fun) when is_list(apps) do
    root = Path.join(System.tmp_dir!(), "relscan-#{System.unique_integer([:positive])}")

    for {release, dirs} <- apps, dir <- dirs do
      File.mkdir_p!(Path.join([root, "rel", release, "lib", dir]))
    end

    try do
      fun.(root)
    after
      File.rm_rf!(root)
    end
  end

  test "reads app => version out of the release lib directory" do
    with_release(
      [{"ops_center", ["cowlib-2.20.0", "phoenix-1.8.4", "castore-1.0.16"]}],
      fn root ->
        assert DepManifest.release_libs_from(root) == %{
                 "cowlib" => "2.20.0",
                 "phoenix" => "1.8.4",
                 "castore" => "1.0.16"
               }
      end
    )
  end

  test "an app name containing digits or a trailing underscore still splits at the version" do
    with_release([{"app", ["x509-0.9.2", "wax_-0.7.0"]}], fn root ->
      assert DepManifest.release_libs_from(root) == %{"x509" => "0.9.2", "wax_" => "0.7.0"}
    end)
  end

  test "a pre-release version keeps its suffix" do
    with_release([{"app", ["ex_money-5.0.0-rc.1"]}], fn root ->
      assert DepManifest.release_libs_from(root) == %{"ex_money" => "5.0.0-rc.1"}
    end)
  end

  test "a project shipping two releases contributes both" do
    # A composed project (main + backend) ships both, so both are real exposure.
    with_release(
      [{"web", ["phoenix-1.8.4"]}, {"backend", ["oban-2.20.0", "phoenix-1.8.4"]}],
      fn root ->
        assert DepManifest.release_libs_from(root) == %{
                 "phoenix" => "1.8.4",
                 "oban" => "2.20.0"
               }
      end
    )
  end

  test "a missing release directory yields an EMPTY map, never a partial one" do
    # This is what makes the caller fall back to mix.lock. An empty manifest that
    # reached ops_center would render as "no vulnerable dependencies" — the silent
    # all-clear that B-1426/B-1430/B-1434/B-1439 keep proving is the worst failure
    # a scanner can have.
    assert DepManifest.release_libs_from("/nonexistent/build/path/prod") == %{}
  end

  test "a directory that is not app-version shaped is skipped, not guessed at" do
    with_release([{"app", ["consolidated", "phoenix-1.8.4"]}], fn root ->
      assert DepManifest.release_libs_from(root) == %{"phoenix" => "1.8.4"}
    end)
  end
end
