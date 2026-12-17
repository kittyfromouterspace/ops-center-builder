defmodule BuildAgent.DepManifest do
  @moduledoc """
  B-057: captures a dependency manifest after a successful build.

  Parses mix.lock and (if present) assets/package-lock.json to produce a
  snapshot of every pinned dep version. Optionally runs mix deps.audit for
  build-time advisories. Gated on BUILD_AGENT_DEPS_AUDIT=true.

  All operations are best-effort — failure logs a warning and returns nil
  so the build outcome is never affected.
  """

  require Logger

  @build_root "/build"
  @audit_timeout_ms 30_000

  @doc """
  Capture a dependency manifest for the given build.

  Returns a manifest map ready for `OpsCenterClient.post_dependency_manifest/3`,
  or nil if the feature is disabled or capture failed entirely.
  """
  def capture(build) do
    if enabled?() do
      do_capture(build)
    else
      nil
    end
  end

  defp enabled? do
    System.get_env("BUILD_AGENT_DEPS_AUDIT") in ["true", "1"]
  end

  defp do_capture(build) do
    project_dir = Path.join(@build_root, build.project_slug)

    elixir_lock = elixir_shipped_deps(build, project_dir)
    elixir_direct = parse_direct_deps(project_dir)
    elixir_advisories = run_deps_audit(project_dir)

    js_data =
      if File.exists?(Path.join([project_dir, "assets", "package.json"])) do
        %{
          js_lock: parse_package_lock(project_dir),
          js_direct: parse_npm_direct(project_dir)
        }
      else
        %{js_lock: nil, js_direct: nil}
      end

    %{
      elixir_lock: elixir_lock,
      elixir_direct: elixir_direct,
      elixir_outdated: nil,
      elixir_advisories: elixir_advisories,
      js_lock: js_data.js_lock,
      js_direct: js_data.js_direct,
      js_outdated: nil,
      js_advisories: nil,
      captured_at: DateTime.to_iso8601(DateTime.utc_now())
    }
  rescue
    err ->
      Logger.warning("DepManifest.capture crashed: #{Exception.message(err)}")
      nil
  end

  # --- Elixir ---

  @doc false
  # B-1540: report what SHIPS, not what is locked.
  #
  # `mix.lock` is a flat map of every resolved dependency across every
  # environment, and it records no `only:` information at all — so a `only: :test`
  # dependency was reported to the vulnerability scanner as if it were serving
  # traffic. The concrete case: `build_agent/cowlib@2.20.0` sat on the alert board
  # for 65 consecutive evaluations, and B-1429 had already established that
  # build_agent's cowboy comes solely from `{:bypass, "~> 2.1", only: :test}` and
  # never ships in the release. It was a lockfile artifact, not an exposure.
  #
  # Generalised, every `only: :test` / `only: :dev` dep — bypass, floki, mox,
  # credo, sobelow, dialyxir and their trees — is a permanent, unactionable noise
  # floor on the one board whose job is to make a REAL exposure visible.
  #
  # The release's own `lib/` directory is the lowest available source of truth:
  # it is what `mix release` actually assembled, it names each app's version in
  # the directory name, and it is immune to the build cache going stale (unlike
  # `_build/prod/lib`, which can retain a dep a later build dropped).
  #
  # FAILS CLOSED, deliberately. If the release directory cannot be read or yields
  # nothing, this falls back to `mix.lock` rather than reporting an empty set. An
  # empty manifest would render as "this project has no vulnerable dependencies",
  # which is the silent all-clear that B-1426/B-1430/B-1434/B-1439 keep proving is
  # the worst failure a scanner can have. Noisier-but-honest beats quiet-and-wrong.
  defp elixir_shipped_deps(build, project_dir) do
    case parse_release_libs(build) do
      libs when is_map(libs) and map_size(libs) > 0 ->
        Logger.info(
          "DepManifest: #{map_size(libs)} shipped dep(s) read from the release (B-1540)"
        )

        libs

      _ ->
        Logger.warning(
          "DepManifest: could not read the release lib dir; falling back to mix.lock, " <>
            "which over-reports test/dev-only deps (B-1540)"
        )

        parse_mix_lock(project_dir)
    end
  end

  # `mix release` writes to `$MIX_BUILD_PATH/rel/<release_name>/lib/<app>-<vsn>`,
  # and build_env/1 points MIX_BUILD_PATH at `/build/_build/<slug>/prod` — NOT the
  # default `<project>/_build/prod`. Reading the default path is the f32945b
  # regression that caused a fleet-wide build outage (B-127), so the path is taken
  # from BuildPipeline rather than rebuilt here.
  #
  # The `*` over release names is intentional: a project with both a main and a
  # backend release ships both, so both contribute.
  defp parse_release_libs(build) do
    build
    |> BuildAgent.BuildPipeline.mix_build_path()
    |> release_libs_from()
  end

  @doc false
  # Split out from the path derivation so the scan is testable: `@build_root` is a
  # compile-time constant, so a test cannot redirect `mix_build_path/1`.
  def release_libs_from(mix_build_path) do
    [mix_build_path, "rel", "*", "lib", "*"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.map(&Path.basename/1)
    |> Enum.flat_map(&split_app_version/1)
    |> Map.new()
  rescue
    err ->
      Logger.debug("DepManifest: release lib scan failed: #{Exception.message(err)}")
      %{}
  end

  # "cowlib-2.20.0" -> {"cowlib", "2.20.0"}. Anchored on the first hyphen followed
  # by a digit, so an app whose NAME contains a hyphen still splits at the version
  # and a pre-release version ("1.0.0-rc.1") keeps its suffix.
  defp split_app_version(dir) do
    case Regex.run(~r/^(.+?)-(\d+(?:\.\d+)*.*)$/, dir) do
      [_, name, version] -> [{name, version}]
      _ -> []
    end
  end

  defp parse_mix_lock(project_dir) do
    case BuildAgent.MixLock.read(project_dir) do
      {:ok, lock_map} ->
        Map.new(lock_map, fn {name, entry} ->
          {to_string(name), extract_version(entry)}
        end)

      {:error, :enoent} ->
        nil

      {:error, reason} ->
        Logger.warning("DepManifest: mix.lock refused: #{inspect(reason)}")
        nil
    end
  end

  # mix.lock entry shapes across hex versions
  defp extract_version({:hex, _name, version, _hash, _opts, _deps, _reg, _cs}), do: version
  defp extract_version({:hex, _name, version, _hash, _opts, _deps, _reg}), do: version
  defp extract_version({:hex, _name, version, _hash, _opts, _deps}), do: version
  defp extract_version({:hex, _name, version, _hash, _opts}), do: version
  defp extract_version({:path, _}), do: "path"
  defp extract_version({:git, _url, ref, _opts}), do: ref
  defp extract_version(_), do: "unknown"

  defp parse_direct_deps(project_dir) do
    mix_exs = Path.join(project_dir, "mix.exs")

    case File.read(mix_exs) do
      {:ok, content} ->
        # Extract {:dep_name, ...} atoms from the deps function — best-effort.
        Regex.scan(~r/\{:([a-z][a-z0-9_]*),/, content)
        |> Enum.map(fn [_, name] -> name end)
        |> Enum.uniq()

      {:error, _} ->
        []
    end
  rescue
    _ -> []
  end

  defp run_deps_audit(project_dir) do
    # mix deps.audit --format json requires mix_audit in the project's deps.
    # Skip silently if unavailable or on non-zero exit without JSON output.
    case run_with_timeout(["mix", "deps.audit", "--format", "json"], project_dir) do
      {:ok, output} ->
        case Jason.decode(output) do
          {:ok, data} when is_map(data) -> data
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  # --- JavaScript ---

  @doc """
  Parse `<project_dir>/assets/package-lock.json` into a `%{name => version}` map.

  Public so the name-extraction rules are testable directly (B-1431). The bug
  this replaced — scope-stripping — was invisible from `capture/1`, which needs
  a build struct and a real checkout.
  """
  def parse_package_lock(project_dir) do
    lock_path = Path.join([project_dir, "assets", "package-lock.json"])

    case File.read(lock_path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, %{"packages" => packages}} when is_map(packages) ->
            # npm v3+: "packages" map, keys are "node_modules/<name>", where
            # <name> may be SCOPED ("@scope/name") and the entry may be nested
            # ("node_modules/a/node_modules/b" for a transitive's own copy).
            #
            # This used to be `String.split("/") |> List.last()`, which threw
            # the scope away: "node_modules/@jridgewell/gen-mapping" was
            # recorded as plain "gen-mapping". That is not cosmetic, it is
            # wrong in both directions:
            #
            #   * FALSE POSITIVE — @jridgewell/gen-mapping (an ordinary
            #     sourcemap library) was matched against MAL-2022-3326,
            #     "Malicious code in gen-mapping", an advisory against the
            #     UNSCOPED package of that name. Real projects carried that
            #     alarming and untrue alert.
            #   * FALSE NEGATIVE — a genuine advisory against any @scope/name
            #     package is looked up under the bare name and never matches,
            #     so it is silently missed. That is the dangerous half.
            #
            # Splitting on the LAST "node_modules/" keeps the scope and
            # correctly unwraps nested entries.
            packages
            |> Map.delete("")
            |> Map.new(fn {path, info} ->
              name = path |> String.split("node_modules/") |> List.last()
              {name, Map.get(info, "version", "unknown")}
            end)

          {:ok, %{"dependencies" => deps}} when is_map(deps) ->
            # npm v2: "dependencies" map keyed by package name
            Map.new(deps, fn {name, info} ->
              {name, Map.get(info, "version", "unknown")}
            end)

          _ ->
            nil
        end

      {:error, _} ->
        nil
    end
  rescue
    _ -> nil
  end

  defp parse_npm_direct(project_dir) do
    pkg_path = Path.join([project_dir, "assets", "package.json"])

    case File.read(pkg_path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, data} ->
            prod = Map.get(data, "dependencies", %{}) |> Map.keys()
            dev = Map.get(data, "devDependencies", %{}) |> Map.keys()
            Enum.uniq(prod ++ dev)

          _ ->
            []
        end

      {:error, _} ->
        []
    end
  rescue
    _ -> []
  end

  # --- Shell helper ---

  defp run_with_timeout([exec | args], cwd) do
    executable = System.find_executable(exec)

    unless executable do
      {:error, :not_found}
    else
      port =
        Port.open(
          {:spawn_executable, executable},
          [:binary, :exit_status, args: args, cd: cwd, stderr_to_stdout: true]
        )

      collect_output(port, "", @audit_timeout_ms)
    end
  end

  defp collect_output(port, acc, timeout) do
    receive do
      {^port, {:data, chunk}} ->
        collect_output(port, acc <> chunk, timeout)

      {^port, {:exit_status, 0}} ->
        {:ok, acc}

      {^port, {:exit_status, _code}} ->
        # Return output even on non-zero so callers can try to parse it
        {:ok, acc}
    after
      timeout ->
        Port.close(port)
        Logger.debug("DepManifest: audit command timed out after #{timeout}ms")
        {:error, :timeout}
    end
  end
end
