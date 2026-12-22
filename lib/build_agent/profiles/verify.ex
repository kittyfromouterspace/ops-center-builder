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
        :nextjs -> nextjs_checks(dir)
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

  defp nextjs_checks(dir) do
    with :ok <- require_file(dir, ".next/standalone/server.js", :missing_next_standalone) do
      prisma_engines(dir)
    end
  end

  # The guest is Alpine with OpenSSL 3 (stack_packages(:nextjs)).
  @guest_prisma_platform "linux-musl-openssl-3.0.x"

  @doc """
  B-12: Prisma's engines must be built for the guest.

  `prisma generate` and `npm ci` pick the engine platform from the `openssl`
  binary on the build machine; without it they silently fetch the OpenSSL 1.1
  engine (`linux-musl`), and the app fails on its first query in the guest.
  Each engine kind that was built (the query engine in
  `node_modules/.prisma/client`, the schema engine in
  `node_modules/@prisma/engines`) must include the guest's platform. A client
  generated to a custom `output` is not looked for.
  """
  @spec prisma_engines(Path.t()) ::
          :ok | {:error, {:prisma_engine_mismatch, %{want: String.t(), found: [String.t()]}}}
  def prisma_engines(dir) do
    if File.regular?(Path.join(dir, "prisma/schema.prisma")) do
      [
        {Path.join(dir, "node_modules/.prisma/client"), ~r/^libquery_engine-(.+)\.so\.node$/},
        {Path.join(dir, "node_modules/@prisma/engines"), ~r/^schema-engine-(.+)$/}
      ]
      |> Enum.map(fn {d, re} -> engine_platforms(d, re) end)
      |> Enum.find_value(:ok, fn
        [] -> nil
        found -> if @guest_prisma_platform in found, do: nil, else: mismatch(found)
      end)
    else
      :ok
    end
  end

  defp engine_platforms(dir, re) do
    case File.ls(dir) do
      {:ok, names} ->
        for name <- names, [_, platform] <- [Regex.run(re, name)], do: platform

      _ ->
        []
    end
    |> Enum.sort()
  end

  defp mismatch(found),
    do: {:error, {:prisma_engine_mismatch, %{want: @guest_prisma_platform, found: found}}}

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
