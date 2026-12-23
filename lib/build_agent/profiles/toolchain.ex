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

  # The PHP lists (base packages, composer.lock extension mapping, default
  # version) live in opscenter-runtime, shared with the coding agent (B-18).
  alias OpsCenter.Runtime.Toolchain.PHP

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

  @doc "Alpine PHP packages for a project (`Toolchain.PHP.packages_for_lock/2`)."
  @spec php_packages_for_lock(Path.t(), String.t()) :: [String.t()]
  def php_packages_for_lock(lock_path, prefix \\ "php84"),
    do: PHP.packages_for_lock(lock_path, prefix)

  @doc """
  The project's PHP version: its `.tool-versions` `php` pin, else the one
  `composer.json` names as one minor line (`8.3.*`; a range such as `^8.2`
  does not count), else the default (`Toolchain.PHP.default_version/0`).
  """
  @spec php_version(Path.t()) :: String.t()
  def php_version(dir),
    do:
      OpsCenter.Runtime.Toolchain.read_pins(dir, %{}, package_files: true)["php"] ||
        PHP.default_version()

  @doc "Alpine's package prefix for the project's PHP (`php84` for 8.4)."
  @spec php_prefix(Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def php_prefix(dir), do: dir |> php_version() |> OpsCenter.Runtime.Toolchain.php_package()

  @doc false
  def default_php, do: PHP.default_version()

  @doc """
  The pins the runtime stages for a PHP build: `php`, and `nodejs` when the
  project has a `package.json` (the asset build runs npm).
  """
  @spec staged_pins(map(), Path.t()) :: map()
  def staged_pins(pins, dir) do
    tools = if File.exists?(Path.join(dir, "package.json")), do: ["php", "nodejs"], else: ["php"]
    Map.take(pins, tools)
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
             :ok <- PHP.verify_composer_installer(installer, sig),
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
