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

  # composer.lock ext-* name → Alpine package (where one exists; every name
  # is checked against Alpine in the profiles test). Extensions built into
  # Alpine's php84 (json, hash, pcre, filter, …) need none.
  @ext_packages %{
    "apcu" => "php84-pecl-apcu",
    "bcmath" => "php84-bcmath",
    "bz2" => "php84-bz2",
    "calendar" => "php84-calendar",
    "ctype" => "php84-ctype",
    "curl" => "php84-curl",
    "dom" => "php84-dom",
    "exif" => "php84-exif",
    "fileinfo" => "php84-fileinfo",
    "ftp" => "php84-ftp",
    "gd" => "php84-gd",
    "gettext" => "php84-gettext",
    "gmp" => "php84-gmp",
    "iconv" => "php84-iconv",
    "igbinary" => "php84-pecl-igbinary",
    "imagick" => "php84-pecl-imagick",
    "intl" => "php84-intl",
    "ldap" => "php84-ldap",
    "mbstring" => "php84-mbstring",
    "mysqli" => "php84-mysqli",
    "opcache" => "php84-opcache",
    "openssl" => "php84-openssl",
    "pcntl" => "php84-pcntl",
    "pdo" => "php84-pdo",
    "pdo_mysql" => "php84-pdo_mysql",
    "pdo_pgsql" => "php84-pdo_pgsql",
    "pdo_sqlite" => "php84-pdo_sqlite",
    "pgsql" => "php84-pgsql",
    "phar" => "php84-phar",
    "posix" => "php84-posix",
    "redis" => "php84-pecl-redis",
    "session" => "php84-session",
    "simplexml" => "php84-simplexml",
    "soap" => "php84-soap",
    "sockets" => "php84-sockets",
    "sodium" => "php84-sodium",
    "sqlite3" => "php84-sqlite3",
    "tokenizer" => "php84-tokenizer",
    "xml" => "php84-xml",
    "xmlreader" => "php84-xmlreader",
    "xmlwriter" => "php84-xmlwriter",
    "xsl" => "php84-xsl",
    "zip" => "php84-zip"
  }

  @doc false
  # Every Alpine package name the mapping can produce (for the test that
  # checks them against Alpine).
  def ext_package_names, do: @ext_packages |> Map.values() |> Enum.uniq()

  @doc "Ensure the toolchain for the build's stack. Returns {:ok, build} | {:error, _}."
  @spec ensure(map()) :: {:ok, map()} | {:error, term()}
  def ensure(build) do
    case Common.stack_of(build) do
      stack when stack in [:laravel, :php_plain] ->
        with :ok <- ensure_packages(build, php_packages(build)),
             :ok <- link_php("/usr/bin", "/usr/local/bin"),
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
    Enum.uniq(@php_base_packages ++ php_extension_packages_for_lock(lock_path))
  end

  @doc """
  Alpine packages for the `ext-*` requirements in `composer.lock`: every
  package's `require` and the root's (`platform`; not `platform-dev`, the
  install is `--no-dev`). Unknown extensions are skipped. The guest image
  gets these too (`Package.write_packages_file/3`), so build and runtime
  agree.
  """
  @spec php_extension_packages_for_lock(Path.t()) :: [String.t()]
  def php_extension_packages_for_lock(lock_path) do
    with {:ok, json} <- File.read(lock_path),
         {:ok, %{} = lock} <- Jason.decode(json) do
      package_reqs =
        lock
        |> Map.get("packages", [])
        |> List.wrap()
        |> Enum.flat_map(fn pkg -> Map.keys((is_map(pkg) && pkg["require"]) || %{}) end)

      root_reqs = Map.keys(lock["platform"] || %{})

      (package_reqs ++ root_reqs)
      |> Enum.filter(&String.starts_with?(&1, "ext-"))
      |> Enum.map(&(&1 |> String.trim_leading("ext-") |> String.downcase()))
      |> Enum.uniq()
      |> Enum.map(&@ext_packages[&1])
      |> Enum.reject(&is_nil/1)
    else
      _ -> []
    end
  end

  @doc """
  B-5157: Alpine's `php84` package installs only `php84`; the `php`
  command comes from `php83`. Composer, `php -l` and Composer scripts run
  `php`, so link `<link_dir>/php` to `<bin_dir>/php84` when `php84` is
  there and no `php` is. An existing `php` is left alone.
  """
  @spec link_php(Path.t(), Path.t()) :: :ok | {:error, term()}
  def link_php(bin_dir, link_dir) do
    php84 = Path.join(bin_dir, "php84")
    link = Path.join(link_dir, "php")

    cond do
      File.exists?(Path.join(bin_dir, "php")) ->
        :ok

      match?({:ok, _}, File.lstat(link)) ->
        :ok

      not File.exists?(php84) ->
        :ok

      true ->
        with :ok <- File.mkdir_p(link_dir) do
          File.ln_s(php84, link)
        end
    end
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
