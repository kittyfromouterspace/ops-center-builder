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
    * everything else — no-op
  """

  alias BuildAgent.Profiles.Common

  @spec run(map()) :: {:ok, map()} | {:error, term()}
  def run(build) do
    dir = Common.project_dir(build)

    case Common.stack_of(build) do
      :laravel -> laravel_assets(build, dir)
      :nextjs -> nextjs_assets(build, dir)
      _ -> {:ok, build}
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

  defp nextjs_assets(build, dir) do
    pkg = Path.join(dir, "package.json")

    if File.exists?(pkg) and build_script?(pkg, "build") do
      run(build, "npm", ["run", "build"], dir, env_override: nextjs_build_env(build))
    else
      {:ok, build}
    end
  end

  @doc """
  The env for a Next.js `npm run build`.

  Next.js inlines `NEXT_PUBLIC_*` into the client bundle at build time, so a
  value set only at runtime never reaches the browser (B-12). The project's
  plain config is passed through for keys with that prefix and string
  values; nothing else from the config is. Values with the prefix are public
  by design (they ship to every browser), so secrets never belong there.
  The build's own settings win over the config.
  """
  @spec nextjs_build_env(map()) :: %{String.t() => String.t()}
  def nextjs_build_env(build) do
    config = Map.get(build, :config) || %{}
    heap = Map.get(config, "build_heap_mb") || "4096"

    public =
      for {"NEXT_PUBLIC_" <> _ = key, value} <- config,
          is_binary(value),
          into: %{},
          do: {key, value}

    Map.merge(public, %{
      "NODE_OPTIONS" => "--max-old-space-size=#{heap} --no-deprecation",
      "NEXT_TELEMETRY_DISABLED" => "1",
      "SKIP_ENV_VALIDATION" => "true"
    })
  end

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
