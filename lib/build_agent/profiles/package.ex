defmodule BuildAgent.Profiles.Package do
  @moduledoc """
  Packaging per non-Elixir stack (B-4732): assemble a staging `app/`
  tree and tar it with a single top-level directory, matching the
  contract `stage_release_tarball/2` + Fusebox image assembly expect
  (strip one component into `/opt/app`).

  Layout rules per stack:

    * laravel — full tree minus `.git`, `node_modules`, `tests`,
      `.env*` (never shipped; runtime env comes from bindings),
      log files, and compiled config caches in `bootstrap/cache/*.php`
      (config must regenerate in-guest against the per-server env).
      Absolute symlinks into the tree are relativised (Common).
    * php_plain — full tree minus `.git`, tests, `.env*`, and `env.php`
      (constants-style DB config is regenerated in-guest from the env
      by the operator's prestart; a shipped copy would carry build-host
      credentials/defaults over the bundle's).
    * nextjs — the standalone output assembled: `.next/standalone`
      contents at the root, `.next/static` copied in, `public/` and the
      repository's `bin/` (the guest start scripts) copied in, plus the
      queue worker bundled to `dist/queue-worker.js` when
      `queue-worker.ts` exists at the repo root.
    * flask — source tree plus dependencies: `.venv` (uv path,
      shebangs rewritten to the guest path) or `_deps` (pip --target
      path). `__pycache__` never ships.
    * static — `public/` when present, else the tree root, plus the
      platform start script at `bin/<release>` when the site ships none
      (B-5432: nginx, `/health`, the in-VM heartbeat).
    * custom — whole tree minus `.git` (operator's contract).
  """

  alias BuildAgent.Profiles.{Common, Verify}

  @spec create(map()) :: {:ok, map()} | {:error, term()}
  def create(build) do
    dir = Common.project_dir(build)
    staging = Common.staging_app_dir(build)
    File.rm_rf!(Path.dirname(staging))
    File.mkdir_p!(staging)

    with :ok <- assemble(build, dir, staging),
         :ok <- write_packages_file(build, dir, staging),
         :ok <- write_version_file(build, dir, staging),
         :ok <- assert_no_env_files(staging),
         :ok <- check_symlinks(staging) do
      case Common.tarball!(build, staging) do
        :ok -> {:ok, build}
        {:error, _} = error -> error
      end
    end
  end

  @spec assemble(map(), Path.t(), Path.t()) :: :ok | {:error, term()}
  def assemble(build, dir, staging) do
    case Common.stack_of(build) do
      :laravel -> laravel_tree(dir, staging)
      :php_plain -> plain_php_tree(dir, staging)
      :nextjs -> nextjs_tree(build, dir, staging)
      :flask -> flask_tree(dir, staging)
      :static -> static_tree(build, dir, staging)
      _ -> Common.copy_tree!(dir, staging, exclude_dirs: [".git", "node_modules"])
    end
  end

  defp static_tree(build, dir, staging) do
    with :ok <- Common.copy_tree!(Verify.static_source_dir(dir), staging, exclude_dirs: [".git"]) do
      ensure_static_start_script(build, staging)
    end
  end

  @doc """
  B-5432: the platform start script for static sites (nginx, `/health`, the
  in-VM heartbeat), written to `bin/<release>` when the site ships no
  executable start script of its own.
  """
  @spec static_start_script_path() :: Path.t()
  def static_start_script_path,
    do: Application.app_dir(:build_agent, "priv/static_site/start.sh")

  defp ensure_static_start_script(build, staging) do
    release = Map.get(build, :release_name) || build.project_slug
    script = Path.join([staging, "bin", release])

    if File.regular?(script) and Bitwise.band(File.stat!(script).mode, 0o111) != 0 do
      :ok
    else
      File.mkdir_p!(Path.dirname(script))
      File.cp!(static_start_script_path(), script)
      File.chmod!(script, 0o755)
    end
  end

  defp laravel_tree(dir, staging) do
    Common.copy_tree!(dir, staging,
      exclude_dirs: [".git", "node_modules", "tests"],
      exclude_paths: [".env", "storage/logs"],
      exclude_regexes: [
        ~r/(^|\/)\.env(\.(?!example$).+)?$/,
        ~r/^bootstrap\/cache\/[^\/]+\.php$/,
        ~r/\.log$/
      ]
    )

    # bootstrap/cache + storage/framework dirs must exist writable in guest.
    for d <- [
          "bootstrap/cache",
          "storage/framework/cache",
          "storage/framework/sessions",
          "storage/framework/views",
          "storage/logs",
          "storage/app"
        ] do
      File.mkdir_p!(Path.join(staging, d))
    end

    :ok
  end

  defp plain_php_tree(dir, staging) do
    Common.copy_tree!(dir, staging,
      exclude_dirs: [".git", "tests", "test"],
      exclude_regexes: [~r/(^|\/)\.env(\.(?!example$).+)?$/, ~r/(^|\/)env\.php$/]
    )
  end

  defp nextjs_tree(build, dir, staging) do
    standalone = Path.join(dir, ".next/standalone")

    with :ok <- require_dir(standalone, :missing_next_standalone),
         :ok <- Common.copy_tree!(standalone, staging, exclude_dirs: [".git"]),
         :ok <- copy_static_assets(dir, staging),
         :ok <- copy_public(dir, staging),
         :ok <- copy_bin(dir, staging),
         :ok <- copy_prisma(dir, staging) do
      bundle_queue_worker(build, dir, staging)
    end
  end

  # B-12: `prisma migrate deploy` in the guest needs the schema, the
  # migrations and the CLI with its engines. The standalone tree carries only
  # what the server imports (the client), so they are added here. Seeds and
  # other files in prisma/ stay out.
  defp copy_prisma(dir, staging) do
    schema = Path.join(dir, "prisma/schema.prisma")

    if File.regular?(schema) do
      File.mkdir_p!(Path.join(staging, "prisma"))
      File.cp!(schema, Path.join(staging, "prisma/schema.prisma"))

      migrations = Path.join(dir, "prisma/migrations")

      if File.dir?(migrations),
        do: Common.copy_tree!(migrations, Path.join(staging, "prisma/migrations"))

      for pkg <- node_closure(Path.join(dir, "node_modules"), ["prisma"]) do
        Common.copy_tree!(
          Path.join(dir, "node_modules/" <> pkg),
          Path.join(staging, "node_modules/" <> pkg),
          exclude_dirs: [".git"]
        )
      end
    end

    :ok
  end

  # The packages `roots` need at runtime, roots included: `dependencies` and
  # `optionalDependencies` from each package.json, resolved in the flat
  # (hoisted) node_modules. A package's own nested node_modules comes with its
  # directory. Not installed (an optional dependency of another platform):
  # skipped.
  defp node_closure(node_modules, roots), do: node_closure(node_modules, roots, MapSet.new())

  defp node_closure(_node_modules, [], seen), do: seen |> MapSet.to_list() |> Enum.sort()

  defp node_closure(node_modules, [pkg | rest], seen) do
    manifest = Path.join([node_modules, pkg, "package.json"])

    cond do
      MapSet.member?(seen, pkg) or not File.regular?(manifest) ->
        node_closure(node_modules, rest, seen)

      true ->
        deps =
          case manifest |> File.read!() |> Jason.decode() do
            {:ok, json} when is_map(json) ->
              Map.keys(json["dependencies"] || %{}) ++
                Map.keys(json["optionalDependencies"] || %{})

            _ ->
              []
          end

        node_closure(node_modules, deps ++ rest, MapSet.put(seen, pkg))
    end
  end

  defp copy_static_assets(dir, staging) do
    src = Path.join(dir, ".next/static")
    dst = Path.join(staging, ".next/static")

    if File.dir?(src) do
      Common.copy_tree!(src, dst, exclude_dirs: [".git"])
      :ok
    else
      :ok
    end
  end

  # B-12: the host starts non-BEAM guests through `bin/<slug>`, `bin/migrate`
  # and `bin/prestart` (the shim contract). The standalone tree carries only
  # what the server imports, so the repository's `bin/` is added here, modes
  # kept (the host runs `bin/<slug>` and `bin/prestart` only when executable).
  # It replaces a traced copy in the standalone tree: the repository is the
  # source.
  defp copy_bin(dir, staging) do
    src = Path.join(dir, "bin")

    if File.dir?(src) do
      dst = Path.join(staging, "bin")
      File.rm_rf!(dst)
      Common.copy_tree!(src, dst, exclude_dirs: [".git"])
    else
      :ok
    end
  end

  defp copy_public(dir, staging) do
    src = Path.join(dir, "public")

    if File.dir?(src) do
      Common.copy_tree!(src, Path.join(staging, "public"), exclude_dirs: [".git"])
      :ok
    else
      :ok
    end
  end

  defp bundle_queue_worker(build, dir, staging) do
    worker = Path.join(dir, "queue-worker.ts")

    if File.exists?(worker) do
      out_dir = Path.join(staging, "dist")
      File.mkdir_p!(out_dir)
      out = Path.join(out_dir, "queue-worker.js")

      case Common.run_cmd("npx", queue_worker_esbuild_args(out), dir, build) do
        :ok -> :ok
        {:error, _} = error -> error
      end
    else
      :ok
    end
  end

  @doc """
  esbuild arguments for `queue-worker.ts`. Prisma stays external (B-12):
  bundled, `@prisma/client` looks for its generated client and engine
  relative to the BUILD tree and fails in the guest; external, Node resolves
  it from the artifact's `node_modules`, which the standalone tree carries.
  """
  @spec queue_worker_esbuild_args(Path.t()) :: [String.t()]
  def queue_worker_esbuild_args(out) do
    [
      "-y",
      "esbuild",
      "queue-worker.ts",
      "--bundle",
      "--platform=node",
      "--target=node20",
      "--external:@prisma/client",
      "--external:.prisma/client",
      "--outfile=#{out}"
    ]
  end

  defp flask_tree(dir, staging) do
    Common.copy_tree!(dir, staging,
      exclude_dirs: [".git", "__pycache__", "tests", "test"],
      exclude_regexes: [~r/(^|\/)\.env(\.(?!example$).+)?$/]
    )

    rewrite_venv_shebangs(dir, staging)
    :ok
  end

  # uv-built venvs carry absolute shebangs to the BUILD path; the guest
  # lives at /opt/app. Rewrite the build prefix to the guest prefix in
  # .venv/bin scripts (text files only, small).
  defp rewrite_venv_shebangs(src_dir, staging) do
    src_venv = Path.join(src_dir, ".venv")
    dst_bin = Path.join(staging, ".venv/bin")

    if File.dir?(dst_bin) do
      old_prefix = Path.join(src_dir, ".venv")
      new_prefix = "/opt/app/.venv"

      dst_bin
      |> Path.join("*")
      |> Path.wildcard()
      |> Enum.each(fn file ->
        if File.regular?(file) and not match?({:ok, _}, File.read_link(file)) do
          case File.read(file) do
            {:ok, content} ->
              if String.contains?(content, <<0>>) == false do
                File.write!(file, String.replace(content, old_prefix, new_prefix))
              end

            _ ->
              :ok
          end
        end
      end)
    end

    _ = src_venv
    :ok
  end

  @version_name ~r/\A[0-9A-Za-z._+-]{1,64}\z/

  @doc """
  B-7: `.opscenter/version` holds the nearest tag reachable from the built
  commit (`git describe --tags --abbrev=0`), without a leading `v` — what
  deploy scripts used to write into `.env` (e.g. Laravel's APP_VERSION). The
  app's start script reads it. No tag, no git checkout, or a tag name outside
  `[0-9A-Za-z._+-]{1,64}` (the repository chooses it, a start script puts it
  in the environment): no file. Never fails the build.
  """
  @spec write_version_file(map(), Path.t(), Path.t()) :: :ok
  def write_version_file(_build, dir, staging) do
    with true <- File.exists?(Path.join(dir, ".git")),
         {out, 0} <-
           System.cmd("git", ["-C", dir, "describe", "--tags", "--abbrev=0"],
             stderr_to_stdout: true
           ),
         version = out |> String.trim() |> String.replace_prefix("v", ""),
         true <- Regex.match?(@version_name, version) do
      path = Path.join(staging, ".opscenter/version")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, version <> "\n")
    end

    :ok
  end

  @doc """
  Stack-default Alpine packages baked into the guest image via the
  bundled `.fusebox-packages` manifest (Fusebox installs/verifies them
  at assembly; the nightly prebake uses the same list from the
  releases-dir copy). Project `packages` files are unioned on top.
  """
  @spec stack_packages(atom(), String.t()) :: [String.t()]
  # Laravel's own requirements (ctype, dom, fileinfo, pdo, session,
  # tokenizer, …) are separate Alpine packages; pcntl/posix are needed by
  # queue workers (Horizon) and the runtime's fpm wrapper. Extensions the
  # app's composer.lock asks for are added per build.
  # `prefix` is Alpine's phpNN for the project's PHP pin (B-5158).
  def stack_packages(stack, prefix \\ "php84")

  def stack_packages(:laravel, prefix) do
    php(
      prefix,
      ~w(fpm opcache ctype curl dom fileinfo iconv mbstring openssl pdo pdo_mysql mysqlnd
         session simplexml sodium tokenizer xml xmlwriter zip intl gd bcmath pcntl posix)
    ) ++ ~w(nginx openssl)
  end

  def stack_packages(:php_plain, prefix) do
    php(prefix, ~w(fpm opcache ctype pdo session mysqlnd pdo_mysql)) ++ ~w(nginx openssl)
  end

  def stack_packages(:nextjs, _), do: ~w(nodejs openssl)
  def stack_packages(:flask, _), do: ~w(python3)
  def stack_packages(:static, _), do: ~w(nginx curl)
  def stack_packages(_stack, _), do: []

  defp php(prefix, suffixes), do: [prefix | Enum.map(suffixes, &"#{prefix}-#{&1}")]

  @doc false
  def write_packages_file(build, dir, staging) do
    stack = Common.stack_of(build)
    prefix = php_prefix(stack, dir)
    defaults = stack_packages(stack, prefix)

    project_pkgs =
      case File.read(Path.join(dir, "packages")) do
        {:ok, content} ->
          content
          |> String.split("\n", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))

        _ ->
          []
      end

    packages = Enum.uniq(defaults ++ lock_extension_packages(build, dir, prefix) ++ project_pkgs)

    if packages != [] do
      File.write!(Path.join(staging, ".fusebox-packages"), Enum.join(packages, "\n") <> "\n")
    end

    :ok
  end

  # The extensions the build installed from composer.lock, so the guest
  # can load what the app was built against.
  defp lock_extension_packages(build, dir, prefix) do
    if Common.stack_of(build) in [:laravel, :php_plain] do
      OpsCenter.Runtime.Toolchain.PHP.extension_packages_for_lock(
        Path.join(dir, "composer.lock"),
        prefix
      )
    else
      []
    end
  end

  # The toolchain step already refused an invalid pin, so fall back quietly.
  defp php_prefix(stack, dir) when stack in [:laravel, :php_plain] do
    case BuildAgent.Profiles.Toolchain.php_prefix(dir) do
      {:ok, prefix} -> prefix
      {:error, _} -> "php84"
    end
  end

  defp php_prefix(_stack, _dir), do: "php84"

  defp require_dir(dir, error) do
    if File.dir?(dir), do: :ok, else: {:error, error}
  end

  # Defense in depth: builders exclude .env* (and env.php for
  # php_plain), but a framework plugin or a nested example could
  # reintroduce one. Fail the build, name the file.
  @doc """
  B-5164: refuse symlinks in the staged tree whose target, resolved from the
  link's own directory, leaves the tree. Absolute targets are refused: the
  host agent unpacks the artifact elsewhere, so an absolute path never
  points into the app. Returns one line per offending link.
  """
  @spec check_symlinks(Path.t()) :: :ok | {:error, String.t()}
  def check_symlinks(staging) do
    root = Path.expand(staging)

    offenders =
      root
      |> Path.join("**/*")
      |> Path.wildcard(match_dot: :dot)
      |> Enum.flat_map(fn path ->
        case File.read_link(path) do
          {:ok, target} ->
            if escapes?(path, target, root),
              do: [{Path.relative_to(path, root), target}],
              else: []

          {:error, _} ->
            []
        end
      end)
      |> Enum.sort()

    case offenders do
      [] ->
        :ok

      _ ->
        {:error,
         Enum.map_join(offenders, "\n", fn {rel, target} ->
           "#{rel} -> #{target} leaves the app tree; make it relative or remove it"
         end)}
    end
  end

  defp escapes?(_path, target, _root) when target == "", do: true

  defp escapes?(path, target, root) do
    case Path.type(target) do
      :absolute ->
        true

      _ ->
        # Lexical resolution from the link's directory: symlinked parents
        # are themselves checked, so following them adds nothing.
        resolved = Path.expand(target, Path.dirname(path))
        not (resolved == root or String.starts_with?(resolved, root <> "/"))
    end
  end

  defp assert_no_env_files(staging) do
    offenders =
      staging
      |> Path.join("**/*")
      |> Path.wildcard(match_dot: :dot)
      |> Enum.filter(fn path ->
        base = Path.basename(path)

        (String.starts_with?(base, ".env") and base != ".env.example" and File.regular?(path)) or
          (base == "env.php" and File.regular?(path))
      end)

    case offenders do
      [] -> :ok
      [first | _] -> {:error, {:env_file_in_artifact, Path.relative_to(first, staging)}}
    end
  end
end
