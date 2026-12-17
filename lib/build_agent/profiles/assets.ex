defmodule BuildAgent.Profiles.Assets do
  @moduledoc """
  Asset build step per non-Elixir stack (B-4732):

    * laravel — `npm ci` (when package.json exists; deps step already
      ran composer) + `npm run build` (vite) when a build script exists
    * nextjs — `npm run build` with a 4 GB heap ceiling (Shimbu-class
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
      heap = Map.get(build.config || %{}, "build_heap_mb") || "4096"

      run(build, "npm", ["run", "build"], dir,
        env_override: %{
          "NODE_OPTIONS" => "--max-old-space-size=#{heap} --no-deprecation",
          "NEXT_TELEMETRY_DISABLED" => "1",
          "SKIP_ENV_VALIDATION" => "true"
        }
      )
    else
      {:ok, build}
    end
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
