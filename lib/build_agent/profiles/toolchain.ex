defmodule BuildAgent.Profiles.Toolchain do
  @moduledoc """
  Toolchain provisioning for non-Elixir profiles (B-4732).

  Elixir stacks keep `BuildPipeline.ensure_toolchain/1` (asdf
  Erlang/Elixir/Node). Here:

    * laravel/php_plain — PHP 8.4 + extensions via apk (musl-native;
      extensions derived from `composer.lock` ext requirements), plus
      Composer fetched once into the persistent sidecar tools dir.
    * nextjs — the existing asdf Node install (elixir toolchain step
      also installs Node; reuse keeps one Node version story).
    * flask — Alpine python3 + pip-installed uv (cached by presence).
    * static/custom — nothing.
  """

  alias BuildAgent.Profiles.Common

  @tools_dir "/build/tools"

  @php_base_packages ~w(
    php84 php84-bcmath php84-ctype php84-curl php84-fileinfo php84-mbstring
    php84-mysqlnd php84-openssl php84-pdo_mysql php84-phar php84-tokenizer
    php84-xml php84-zip
  )

  # composer.lock ext-* name → Alpine package (where one exists).
  @ext_packages %{
    "bz2" => "php84-bz2",
    "calendar" => "php84-calendar",
    "curl" => "php84-curl",
    "dom" => "php84-dom",
    "exif" => "php84-exif",
    "fileinfo" => "php84-fileinfo",
    "ftp" => "php84-ftp",
    "gd" => "php84-gd",
    "gmp" => "php84-gmp",
    "intl" => "php84-intl",
    "mbstring" => "php84-mbstring",
    "mysqli" => "php84-mysqli",
    "openssl" => "php84-openssl",
    "pcntl" => "php84-pcntl",
    "pdo" => "php84-pdo",
    "pdo_mysql" => "php84-pdo_mysql",
    "pdo_pgsql" => "php84-pdo_pgsql",
    "pgsql" => "php84-pgsql",
    "simplexml" => "php84-simplexml",
    "sodium" => "php84-sodium",
    "xml" => "php84-xml",
    "zip" => "php84-zip"
  }

  @doc "Ensure the toolchain for the build's stack. Returns {:ok, build} | {:error, _}."
  @spec ensure(map()) :: {:ok, map()} | {:error, term()}
  def ensure(build) do
    case Common.stack_of(build) do
      stack when stack in [:laravel, :php_plain] ->
        with :ok <- ensure_packages(build, php_packages(build)),
             :ok <- ensure_composer(build) do
          {:ok, build}
        end

      :nextjs ->
        BuildAgent.BuildPipeline.ensure_toolchain(build)

      :flask ->
        with :ok <- ensure_packages(build, ["python3", "py3-pip"]),
             :ok <- ensure_uv(build) do
          {:ok, build}
        end

      _ ->
        {:ok, build}
    end
  end

  @doc """
  Alpine PHP packages for a project: the base set plus every
  `ext-*` requirement found in `composer.lock` that has a known
  mapping. Pure function (lock path in, package list out) for tests.
  """
  @spec php_packages_for_lock(Path.t()) :: [String.t()]
  def php_packages_for_lock(lock_path) do
    exts =
      case File.read(lock_path) do
        {:ok, json} ->
          case Jason.decode(json) do
            {:ok, %{"packages" => packages}} ->
              packages
              |> Enum.flat_map(fn pkg -> Map.keys(pkg["require"] || %{}) end)
              |> Enum.filter(&String.starts_with?(&1, "ext-"))
              |> Enum.map(&String.trim_leading(&1, "ext-"))
              |> Enum.uniq()

            _ ->
              []
          end

        _ ->
          []
      end

    mapped = Enum.map(exts, fn ext -> @ext_packages[ext] end) |> Enum.reject(&is_nil/1)
    Enum.uniq(@php_base_packages ++ mapped)
  end

  defp php_packages(build) do
    lock = Path.join(Common.project_dir(build), "composer.lock")
    php_packages_for_lock(lock)
  end

  defp ensure_packages(_build, []) do
    :ok
  end

  defp ensure_packages(build, packages) do
    missing = Enum.reject(packages, &apk_installed?/1)

    if missing == [] do
      :ok
    else
      Common.run_cmd("apk", ["add", "--no-cache" | missing], "/tmp", build, trusted: true)
    end
  end

  defp apk_installed?(pkg) do
    case System.cmd("apk", ["info", "-e", pkg], stderr_to_stdout: true) do
      {_out, 0} -> true
      _ -> false
    end
  end

  defp ensure_composer(build) do
    cond do
      System.find_executable("composer") ->
        :ok

      File.regular?(composer_phar()) ->
        :ok

      true ->
        File.mkdir_p!(@tools_dir)
        installer = Path.join(@tools_dir, "composer-setup.php")
        sig_path = Path.join(@tools_dir, "composer-setup.sig")

        with :ok <-
               Common.run_cmd(
                 "curl",
                 ["-fsS", "https://getcomposer.org/installer", "-o", installer],
                 @tools_dir,
                 build,
                 trusted: true
               ),
             :ok <-
               Common.run_cmd(
                 "curl",
                 ["-fsS", "https://composer.github.io/installer.sig", "-o", sig_path],
                 @tools_dir,
                 build,
                 trusted: true
               ),
             {:ok, sig} <- File.read(sig_path),
             :ok <- verify_composer_installer(installer, sig),
             :ok <-
               Common.run_cmd(
                 "php",
                 [
                   Path.join(@tools_dir, "composer-setup.php"),
                   "--install-dir=#{@tools_dir}",
                   "--filename=composer.phar",
                   "--2"
                 ],
                 @tools_dir,
                 build,
                 trusted: true
               ) do
          :ok
        end
    end
  end

  @doc """
  Checks the downloaded Composer installer against the SHA-384 signature
  Composer publishes at https://composer.github.io/installer.sig (the procedure
  documented at getcomposer.org/download). A mismatch deletes the installer so
  it can never be run.
  """
  @spec verify_composer_installer(Path.t(), binary()) ::
          :ok | {:error, :composer_installer_checksum_mismatch}
  def verify_composer_installer(installer_path, published_sig) do
    expected = published_sig |> String.trim() |> String.downcase()

    actual =
      :crypto.hash(:sha384, File.read!(installer_path)) |> Base.encode16(case: :lower)

    if Regex.match?(~r/\A[0-9a-f]{96}\z/, expected) and
         actual == expected do
      :ok
    else
      File.rm(installer_path)
      {:error, :composer_installer_checksum_mismatch}
    end
  end

  @doc "Path to the sidecar Composer phar (or :composer when on PATH)."
  @spec composer_cmd() :: binary()
  def composer_cmd do
    if System.find_executable("composer"), do: "composer", else: composer_phar()
  end

  defp composer_phar, do: Path.join(@tools_dir, "composer.phar")

  defp ensure_uv(build) do
    cond do
      System.find_executable("uv") ->
        :ok

      true ->
        Common.run_cmd(
          "pip3",
          ["install", "--break-system-packages", "uv"],
          "/tmp",
          build,
          env_override: %{"PIP_BREAK_SYSTEM_PACKAGES" => "1"},
          trusted: true
        )
        |> case do
          :ok -> :ok
          {:error, _} = error -> error
        end
    end
  end
end
