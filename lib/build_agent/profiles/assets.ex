defmodule BuildAgent.Profiles.Assets do
  @moduledoc """
  Asset build step per non-Elixir stack (B-4732):

    * laravel — `npm ci` (when package.json exists; deps step already
      ran composer) + `npm run build` (vite) when a build script exists
    * nextjs — `npm run build` with a 4 GB heap ceiling (larger apps'
      builds OOM at Node defaults; the build VM is sized for this) and
      telemetry off. `SKIP_ENV_VALIDATION` is set so apps whose env
      schema validates at import don't fail the build on missing
      production env — runtime env arrives via bindings at boot.
      The project's plain config keys named `NEXT_PUBLIC_*` (string or
      number values) are passed to the build, because Next.js inlines them
      into the browser bundle; a build secret with that prefix fails the
      build (B-6, see `nextjs_build_env/1`).
    * everything else — no-op
  """

  alias BuildAgent.Profiles.Common

  @spec run(map()) :: {:ok, map()} | {:error, term()}
  def run(build) do
    dir = Common.project_dir(build)

    case Common.stack_of(build) do
      :laravel ->
        laravel_assets(build, dir)

      :nextjs ->
        with {:ok, env} <- nextjs_build_env(build), do: nextjs_assets(build, dir, env)

      _ ->
        {:ok, build}
    end
  end

  defp laravel_assets(build, dir) do
    pkg = Path.join(dir, "package.json")

    if File.exists?(pkg) and build_script?(pkg, "build") do
      with {:ok, _} <- run(build, "npm", ["ci", "--no-audit", "--no-fund"], dir),
           {:ok, _} <- run(build, "npm", ["run", "build"], dir) do
        {:ok, build}
      end
    else
      {:ok, build}
    end
  end

  defp nextjs_assets(build, dir, env) do
    pkg = Path.join(dir, "package.json")

    if File.exists?(pkg) and build_script?(pkg, "build") do
      run(build, "npm", ["run", "build"], dir, env_override: env)
    else
      {:ok, build}
    end
  end

  @public_prefix "NEXT_PUBLIC_"
  @public_name ~r/\ANEXT_PUBLIC_[A-Za-z0-9_]+\z/

  @doc """
  The env for a Next.js `npm run build`, or the reason the build must stop.

  Next.js inlines `NEXT_PUBLIC_*` into the client bundle at build time, so a
  value set only at runtime never reaches the browser (B-12). The project's
  plain config is passed through for keys with that prefix; nothing else
  from the config is. String values pass as they are, numbers stringified.
  The build's own settings win over the config.

  The build fails, naming the key and never its value (B-6), when:

    * a config key has the prefix but is not an env-var-safe name;
    * a config value with the prefix is not a string or a number;
    * a build secret's name has the prefix. Build secrets are in every
      build command's env, so Next.js would inline that secret into the
      browser bundle, whether or not the config has the same key. The claim
      payload carries no other marker of secret-bound keys.
  """
  @spec nextjs_build_env(map()) :: {:ok, %{String.t() => String.t()}} | {:error, String.t()}
  def nextjs_build_env(build) do
    config = Map.get(build, :config) || %{}
    heap = Map.get(config, "build_heap_mb") || "4096"

    with :ok <- check_public_secrets(Map.get(build, :secrets) || %{}),
         {:ok, public} <- public_config(config) do
      {:ok,
       Map.merge(public, %{
         "NODE_OPTIONS" => "--max-old-space-size=#{heap} --no-deprecation",
         "NEXT_TELEMETRY_DISABLED" => "1",
         "SKIP_ENV_VALIDATION" => "true"
       })}
    end
  end

  defp check_public_secrets(secrets) do
    case secrets |> Map.keys() |> Enum.map(&to_string/1) |> Enum.filter(&public_key?/1) do
      [] ->
        :ok

      keys ->
        {:error,
         "build secret(s) #{join_keys(keys)} would be inlined into the browser bundle: " <>
           "Next.js ships every #{@public_prefix}* build env value to the browser. " <>
           "Rename the secret, or set a public value as plain config"}
    end
  end

  defp public_config(config) do
    public = for {key, value} <- config, is_binary(key), public_key?(key), do: {key, value}

    with :ok <- check(public, fn {k, _} -> not Regex.match?(@public_name, k) end, &bad_name/1),
         :ok <- check(public, fn {_, v} -> not (is_binary(v) or is_number(v)) end, &bad_value/1) do
      {:ok, Map.new(public, fn {k, v} -> {k, to_string(v)} end)}
    end
  end

  defp public_key?(key), do: String.starts_with?(key, @public_prefix)

  defp check(pairs, bad?, message) do
    case pairs |> Enum.filter(bad?) |> Enum.map(&elem(&1, 0)) do
      [] -> :ok
      keys -> {:error, message.(keys)}
    end
  end

  defp bad_name(keys),
    do:
      "config key(s) #{join_keys(keys)} are not valid environment variable names (A-Z, a-z, 0-9, _)"

  defp bad_value(keys),
    do:
      "config key(s) #{join_keys(keys)} must have a string or number value to reach the Next.js build"

  # Key names only, quoted, so a stray newline or space is visible; values never.
  defp join_keys(keys), do: keys |> Enum.sort() |> Enum.map_join(", ", &inspect/1)

  defp build_script?(pkg_path, script) do
    case File.read(pkg_path) do
      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, %{"scripts" => scripts}} -> is_binary(scripts[script])
          _ -> false
        end

      _ ->
        false
    end
  end

  defp run(build, cmd, args, dir, opts \\ []) do
    case Common.run_cmd(cmd, args, dir, build, opts) do
      :ok -> {:ok, build}
      {:error, _} = error -> error
    end
  end
end
