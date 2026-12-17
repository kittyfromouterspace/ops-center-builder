defmodule BuildAgent.DepManifestNpmNamesTest do
  @moduledoc """
  B-1431 — npm package names must keep their scope.

  `parse_package_lock/1` extracted names with `String.split("/") |> List.last()`,
  which silently threw the scope away: "node_modules/@jridgewell/gen-mapping"
  was recorded as plain "gen-mapping". Wrong in both directions:

    * FALSE POSITIVE — @jridgewell/gen-mapping, an ordinary sourcemap library,
      was matched against MAL-2022-3326 "Malicious code in gen-mapping", an
      advisory against the UNSCOPED package. Real projects
      carried that alarming and untrue alert on 2026-09-08.
    * FALSE NEGATIVE — a real advisory against any @scope/name package is
      looked up under the bare name and never matches. That is the dangerous
      half, and it is silent.
  """
  use ExUnit.Case, async: true

  alias BuildAgent.DepManifest

  defp with_lock(json, fun) do
    dir = Path.join(System.tmp_dir!(), "depmanifest-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "assets"))
    File.write!(Path.join([dir, "assets", "package-lock.json"]), json)

    try do
      fun.(dir)
    after
      File.rm_rf!(dir)
    end
  end

  test "a scoped package keeps its scope" do
    json =
      ~s({"packages": {"": {}, "node_modules/@jridgewell/gen-mapping": {"version": "0.3.13"}}})

    with_lock(json, fn dir ->
      parsed = DepManifest.parse_package_lock(dir)

      assert parsed["@jridgewell/gen-mapping"] == "0.3.13"

      refute Map.has_key?(parsed, "gen-mapping"),
             "scope was stripped — this is the MAL-2022-3326 false positive"
    end)
  end

  test "an unscoped package is unchanged" do
    json = ~s({"packages": {"": {}, "node_modules/picomatch": {"version": "2.3.2"}}})

    with_lock(json, fn dir ->
      assert DepManifest.parse_package_lock(dir)["picomatch"] == "2.3.2"
    end)
  end

  test "a nested transitive copy is unwrapped to its own name" do
    json =
      ~s({"packages": {"": {}, "node_modules/tinyglobby/node_modules/picomatch": {"version": "4.0.4"}}})

    with_lock(json, fn dir ->
      parsed = DepManifest.parse_package_lock(dir)

      assert parsed["picomatch"] == "4.0.4"
      refute Map.has_key?(parsed, "node_modules/tinyglobby/node_modules/picomatch")
    end)
  end

  test "a nested SCOPED copy keeps its scope too" do
    json =
      ~s({"packages": {"": {}, "node_modules/vite/node_modules/@esbuild/linux-x64": {"version": "0.21.5"}}})

    with_lock(json, fn dir ->
      assert DepManifest.parse_package_lock(dir)["@esbuild/linux-x64"] == "0.21.5"
    end)
  end

  test "a missing lockfile yields nil rather than raising" do
    dir = Path.join(System.tmp_dir!(), "depmanifest-none-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    try do
      assert DepManifest.parse_package_lock(dir) == nil
    after
      File.rm_rf!(dir)
    end
  end
end
