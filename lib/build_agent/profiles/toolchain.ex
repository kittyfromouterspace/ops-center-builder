defmodule BuildAgent.Profiles.Toolchain do
  @moduledoc """
  Toolchain provisioning for non-Elixir profiles (B-4732).

  Elixir stacks keep `BuildPipeline.ensure_toolchain/1` (asdf
  Erlang/Elixir/Node). Here:

    * laravel/php_plain — Alpine's phpNN for the `.tool-versions` `php` pin
      (default 8.4) + extensions via apk (musl-native; extensions derived
      from `composer.lock` ext requirements), staged under asdf by
      `OpsCenter.Runtime.Toolchain` so the `php` shim picks it (B-5158),
      plus Composer fetched once into the persistent sidecar tools dir.
    * nextjs — the existing asdf Node install (elixir toolchain step
      also installs Node; reuse keeps one Node version story).
    * flask — Alpine python3 + pip-installed uv (cached by presence).
    * static/custom — nothing.
  """

  alias BuildAgent.Profiles.Common

  @tools_dir "/build/tools"

  # Suffixes of Alpine's phpNN-<suffix> packages; the prefix (php82/83/84)
  # comes from the project's `php` pin (B-5158).
  @php_base_suffixes ~w(
    bcmath ctype curl fileinfo mbstring mysqlnd openssl pdo_mysql phar tokenizer xml zip
  )

  @default_php "8.4"

  # composer.lock ext-* name → Alpine package suffix (where one exists; every
  # name is checked against Alpine in the profiles test). Extensions built into
  # Alpine's phpNN (json, hash, pcre, filter, …) need none.
  @ext_packages %{
    "apcu" => "pecl-apcu",
    "bcmath" => "bcmath",
    "bz2" => "bz2",
    "calendar" => "calendar",
    "ctype" => "ctype",
    "curl" => "curl",
    "dom" => "dom",
    "exif" => "exif",
    "fileinfo" => "fileinfo",
    "ftp" => "ftp",
    "gd" => "gd",
    "gettext" => "gettext",
    "gmp" => "gmp",
    "iconv" => "iconv",
    "igbinary" => "pecl-igbinary",
    "imagick" => "pecl-imagick",
    "intl" => "intl",
    "ldap" => "ldap",
    "mbstring" => "mbstring",
    "mysqli" => "mysqli",
    "opcache" => "opcache",
    "openssl" => "openssl",
    "pcntl" => "pcntl",
    "pdo" => "pdo",
    "pdo_mysql" => "pdo_mysql",
    "pdo_pgsql" => "pdo_pgsql",
    "pdo_sqlite" => "pdo_sqlite",
    "pgsql" => "pgsql",
    "phar" => "phar",
    "posix" => "posix",
    "redis" => "pecl-redis",
    "session" => "session",
    "simplexml" => "simplexml",
    "soap" => "soap",
    "sockets" => "sockets",
    "sodium" => "sodium",
    "sqlite3" => "sqlite3",
    "tokenizer" => "tokenizer",
    "xml" => "xml",
    "xmlreader" => "xmlreader",
    "xmlwriter" => "xmlwriter",
    "xsl" => "xsl",
    "zip" => "zip"
  }

  @doc false
  # Every Alpine package name the mapping can produce (for the test that
  # checks them against Alpine).
  def ext_package_names(prefix \\ "php84"),
    do: @ext_packages |> Map.values() |> Enum.uniq() |> Enum.map(&"#{prefix}-#{&1}")

  @doc "Ensure the toolchain for the build's stack. Returns {:ok, build} | {:error, _}."
  @spec ensure(map()) :: {:ok, map()} | {:error, term()}
  def ensure(build) do
    case Common.stack_of(build) do
      stack when stack in [:laravel, :php_plain] ->
        dir = Common.project_dir(build)
        pins = BuildAgent.BuildPipeline.project_pins(dir, stack)

        with {:ok, prefix} <- php_prefix(dir),
             :ok <-
               ensure_packages(
                 build,
                 php_packages_for_lock(Path.join(dir, "composer.lock"), prefix)
               ),
             :ok <- BuildAgent.BuildPipeline.ensure_staged_tools(build, staged_pins(pins, dir)),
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
  @spec php_packages_for_lock(Path.t(), String.t()) :: [String.t()]
  def php_packages_for_lock(lock_path, prefix \\ "php84") do
    base = [prefix | Enum.map(@php_base_suffixes, &"#{prefix}-#{&1}")]
    Enum.uniq(base ++ php_extension_packages_for_lock(lock_path, prefix))
  end

  @doc """
  The project's PHP version: its `.tool-versions` `php` pin, else
  #{@default_php}.
  """
  @spec php_version(Path.t()) :: String.t()
  def php_version(dir), do: OpsCenter.Runtime.Toolchain.read_pins(dir)["php"] || @default_php

  @doc "Alpine's package prefix for the project's PHP (`php84` for 8.4)."
  @spec php_prefix(Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def php_prefix(dir), do: dir |> php_version() |> OpsCenter.Runtime.Toolchain.php_package()

  @doc false
  def default_php, do: @default_php

  @doc """
  The pins the runtime stages for a PHP build: `php`, and `nodejs` when the
  project has a `package.json` (the asset build runs npm).
  """
  @spec staged_pins(map(), Path.t()) :: map()
  def staged_pins(pins, dir) do
    tools = if File.exists?(Path.join(dir, "package.json")), do: ["php", "nodejs"], else: ["php"]
    Map.take(pins, tools)
  end

  @doc """
  Alpine packages for the `ext-*` requirements in `composer.lock`: every
  package's `require` and the root's (`platform`; not `platform-dev`, the
  install is `--no-dev`). Unknown extensions are skipped. The guest image
  gets these too (`Package.write_packages_file/3`), so build and runtime
  agree.
  """
  @spec php_extension_packages_for_lock(Path.t(), String.t()) :: [String.t()]
  def php_extension_packages_for_lock(lock_path, prefix \\ "php84") do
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
      |> Enum.map(&"#{prefix}-#{&1}")
    else
      _ -> []
    end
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
