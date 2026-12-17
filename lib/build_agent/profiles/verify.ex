defmodule BuildAgent.Profiles.Verify do
  @moduledoc """
  Post-build/pre-package verification per non-Elixir stack (B-4732).
  Each check is a specific, named failure — "the artifact would not
  boot because X is missing" — never a generic assert.
  """

  alias BuildAgent.Profiles.Common

  @spec run(map()) :: {:ok, map()} | {:error, term()}
  def run(build) do
    dir = Common.project_dir(build)

    result =
      case Common.stack_of(build) do
        :laravel -> laravel_checks(dir)
        :php_plain -> require_file(dir, "index.php", :missing_php_entry)
        :nextjs -> require_file(dir, ".next/standalone/server.js", :missing_next_standalone)
        :flask -> flask_checks(build, dir)
        :static -> require_file(static_source_dir(dir), "index.html", :missing_static_index)
        _ -> :ok
      end

    case result do
      :ok -> {:ok, build}
      {:error, _} = error -> error
    end
  end

  defp laravel_checks(dir) do
    with :ok <- require_file(dir, "public/index.php", :missing_laravel_front_controller),
         :ok <- require_file(dir, "artisan", :missing_artisan) do
      :ok
    end
  end

  defp flask_checks(build, dir) do
    case flask_entry_file(build, dir) do
      nil -> {:error, :missing_flask_entry}
      entry -> require_file(dir, entry, :missing_flask_entry)
    end
  end

  @doc """
  The flask entry module file: `config["flask_app"]` (`"module:attr"`)
  wins, then `wsgi.py`, then `app.py`.
  """
  @spec flask_entry_file(map(), Path.t()) :: String.t() | nil
  def flask_entry_file(build, dir) do
    configured = get_in(build, [Access.key(:config), Access.key("flask_app")])

    cond do
      is_binary(configured) and configured != "" ->
        configured |> String.split(":") |> hd() |> String.replace(".", "/") |> Kernel.<>(".py")

      File.exists?(Path.join(dir, "wsgi.py")) ->
        "wsgi.py"

      File.exists?(Path.join(dir, "app.py")) ->
        "app.py"

      true ->
        nil
    end
  end

  @doc "Where static files come from: `public/` when present, else the repo root."
  @spec static_source_dir(Path.t()) :: Path.t()
  def static_source_dir(dir) do
    public = Path.join(dir, "public")
    if File.dir?(public), do: public, else: dir
  end

  defp require_file(dir, rel, error) do
    if File.regular?(Path.join(dir, rel)), do: :ok, else: {:error, error}
  end
end
