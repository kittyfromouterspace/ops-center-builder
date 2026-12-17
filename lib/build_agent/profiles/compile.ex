defmodule BuildAgent.Profiles.Compile do
  @moduledoc """
  Compile step per non-Elixir stack (B-4732). Almost everything is a
  no-op here by design — the work lives in deps (composer install runs
  post-autoload-dump; prisma generate happens with deps) and assets
  (vite/next builds). The one real compile: syntax-check the PHP entry
  and Python entry so a broken tree fails at build, not at guest boot.
  """

  alias BuildAgent.Profiles.Common

  @spec run(map()) :: {:ok, map()} | {:error, term()}
  def run(build) do
    dir = Common.project_dir(build)

    case Common.stack_of(build) do
      stack when stack in [:laravel, :php_plain] ->
        lint_php(build, dir)

      :flask ->
        lint_python(build, dir)

      _ ->
        {:ok, build}
    end
  end

  defp lint_php(build, dir) do
    entry = Path.join(dir, "index.php")

    if File.exists?(entry) do
      case Common.run_cmd("php", ["-l", entry], dir, build) do
        :ok -> {:ok, build}
        {:error, _} = error -> error
      end
    else
      {:ok, build}
    end
  end

  defp lint_python(build, dir) do
    entry = BuildAgent.Profiles.Verify.flask_entry_file(build, dir)

    if entry && File.exists?(Path.join(dir, entry)) do
      case Common.run_cmd("python3", ["-m", "py_compile", entry], dir, build) do
        :ok -> {:ok, build}
        {:error, _} = error -> error
      end
    else
      {:ok, build}
    end
  end
end
