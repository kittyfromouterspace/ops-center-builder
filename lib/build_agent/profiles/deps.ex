defmodule BuildAgent.Profiles.Deps do
  @moduledoc """
  Dependency installation per non-Elixir stack (B-4732).

  Everything runs inside the project checkout on the (Alpine/musl)
  build VM — never copy `node_modules`/`vendor` from a glibc dev
  machine in: native addons and interpreter binaries must be the
  musl ones the guest will execute.
  """

  alias BuildAgent.Profiles.{Common, Toolchain}

  @spec install(map()) :: {:ok, map()} | {:error, term()}
  def install(build) do
    dir = Common.project_dir(build)

    case Common.stack_of(build) do
      stack when stack in [:laravel, :php_plain] ->
        composer_install(build, dir)

      :nextjs ->
        with {:ok, _} <- npm_ci(build, dir),
             {:ok, _} <- prisma_generate(build, dir) do
          {:ok, build}
        end

      :flask ->
        flask_deps(build, dir)

      _ ->
        {:ok, build}
    end
  end

  # --- PHP ------------------------------------------------------------------

  defp composer_install(build, dir) do
    composer_json = Path.join(dir, "composer.json")

    if File.exists?(composer_json) do
      # post-autoload-dump scripts (package:discover etc.) boot the app,
      # which requires an APP_KEY + .env-shaped environment. Supply a
      # throwaway one for the install only; real keys come from env
      # bindings at runtime and .env* never enters the artifact
      # (Package step enforces that).
      dummy_key = "base64:" <> Base.encode64(:crypto.strong_rand_bytes(32))

      cmd =
        case Toolchain.composer_cmd() do
          "composer" -> "composer"
          phar -> phar
        end

      args =
        if cmd == "composer" do
          ["install", "--no-dev", "--optimize-autoloader"]
        else
          [cmd, "install", "--no-dev", "--optimize-autoloader"]
        end

      real_cmd = if cmd == "composer", do: "composer", else: "php"

      run(build, real_cmd, args, dir,
        env_override: %{
          "APP_KEY" => dummy_key,
          "APP_ENV" => "local",
          "COMPOSER_NO_INTERACTION" => "1"
        }
      )
    else
      {:ok, build}
    end
  end

  # --- Node -----------------------------------------------------------------

  defp prisma_generate(build, dir) do
    schema = Path.join(dir, "prisma/schema.prisma")

    if File.exists?(schema) do
      # Generate HERE (musl build VM) — the client in the artifact must
      # carry musl/openssl engine binaries, never the dev machine's.
      run(build, "npx", ["prisma", "generate"], dir,
        env_override: %{
          "DATABASE_URL" => System.get_env("DATABASE_URL") || "mysql://u:p@localhost:3306/db"
        }
      )
    else
      {:ok, build}
    end
  end

  # --- Python ---------------------------------------------------------------

  defp flask_deps(build, dir) do
    cond do
      File.exists?(Path.join(dir, "uv.lock")) and File.exists?(Path.join(dir, "pyproject.toml")) ->
        run(build, "uv", ["sync", "--frozen", "--no-dev"], dir)

      File.exists?(Path.join(dir, "requirements.txt")) ->
        target = Path.join(dir, "_deps")

        run(
          build,
          "pip3",
          ["install", "--break-system-packages", "--target", target, "-r", "requirements.txt"],
          dir,
          env_override: %{"PIP_BREAK_SYSTEM_PACKAGES" => "1"}
        )

      true ->
        {:ok, build}
    end
  end

  # --- helpers --------------------------------------------------------------

  defp npm_ci(build, dir) do
    if File.exists?(Path.join(dir, "package.json")) do
      run(build, "npm", ["ci", "--no-audit", "--no-fund"], dir)
    else
      {:ok, build}
    end
  end

  defp run(build, cmd, args, dir, opts \\ []) do
    case Common.run_cmd(cmd, args, dir, build, opts) do
      :ok -> {:ok, build}
      {:error, _} = error -> error
    end
  end
end
