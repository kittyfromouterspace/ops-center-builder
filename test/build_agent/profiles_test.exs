defmodule BuildAgent.ProfilesTest do
  @moduledoc """
  B-4732: filesystem-level packaging contracts per stack. These tests
  exercise assemble/3 + pure helpers only — no toolchain execution
  (composer/npm/uv run on the build VM in real builds).
  """
  use ExUnit.Case, async: true

  alias BuildAgent.Profiles.{Common, Package, Toolchain, Verify}

  defp tmp_tree(files) do
    root = Path.join(System.tmp_dir!(), "profiles_#{System.unique_integer([:positive])}")

    Enum.each(files, fn {rel, content} ->
      path = Path.join(root, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end)

    on_exit(fn -> File.rm_rf!(root) end)
    root
  end

  defp build(stack, config \\ %{}),
    do: %{project_slug: "demo", version: "1", stack: stack, config: config}

  defp staging(root), do: Path.join(root, "staging/app")

  describe "static" do
    test "packages public/ contents at the app root" do
      root =
        tmp_tree([
          {"public/index.html", "<h1>hi</h1>"},
          {"public/style.css", "body{}"},
          {"README.md", "not shipped from public/"}
        ])

      assert :ok = Package.assemble(build(:static), root, staging(root))
      assert File.read!(Path.join(staging(root), "index.html")) == "<h1>hi</h1>"
      refute File.exists?(Path.join(staging(root), "README.md"))
    end

    # B-5432: a static site needs only its pages.
    test "a tree without a start script gets the platform one, executable" do
      root = tmp_tree([{"public/index.html", "<h1>hi</h1>"}])

      assert :ok = Package.assemble(build(:static), root, staging(root))
      script = Path.join(staging(root), "bin/demo")
      assert File.read!(script) == File.read!(Package.static_start_script_path())
      assert Bitwise.band(File.stat!(script).mode, 0o111) == 0o111
    end

    test "the start script takes the release name when there is one" do
      root = tmp_tree([{"index.html", "<h1>hi</h1>"}])
      build = Map.put(build(:static), :release_name, "site")

      assert :ok = Package.assemble(build, root, staging(root))
      assert File.exists?(Path.join(staging(root), "bin/site"))
      refute File.exists?(Path.join(staging(root), "bin/demo"))
    end

    test "a repository's own start script is kept as it is" do
      root =
        tmp_tree([{"public/index.html", "<h1>hi</h1>"}, {"public/bin/demo", "#!/bin/sh\nown\n"}])

      File.chmod!(Path.join(root, "public/bin/demo"), 0o755)

      assert :ok = Package.assemble(build(:static), root, staging(root))
      assert File.read!(Path.join(staging(root), "bin/demo")) == "#!/bin/sh\nown\n"
    end

    test "the guest gets nginx and curl" do
      assert Package.stack_packages(:static) == ["nginx", "curl"]
    end
  end

  describe "the platform start script for static sites (B-5432)" do
    setup do
      %{script: File.read!(Package.static_start_script_path())}
    end

    test "is valid sh" do
      assert {_, 0} = System.cmd("sh", ["-n", Package.static_start_script_path()])
    end

    test "serves /health and hides the start script and dot files", %{script: script} do
      assert script =~ "location = /health"
      assert script =~ "location ^~ /bin/ { return 404; }"
      assert script =~ ~S"location ~ /\. { return 404; }"
      assert script =~ "autoindex off;"
      assert script =~ "pid /run/app.pid;"
    end

    test "reports to the control plane only after /health answers", %{script: script} do
      assert script =~ "HEARTBEAT_ENDPOINT"
      assert script =~ "Authorization: Bearer $HEARTBEAT_TOKEN"
      {probe, _} = :binary.match(script, "/health\"")
      {post, _} = :binary.match(script, "-X POST")
      assert probe < post
    end

    test "stop ends the heartbeat loop and nginx", %{script: script} do
      [_, stop] = String.split(script, "\n  stop)", parts: 2)
      assert stop =~ "stop_heartbeat"
      assert stop =~ "/run/app.pid"
    end
  end

  describe "laravel" do
    test "excludes .env, node_modules, tests and compiled caches; keeps vendor + public" do
      root =
        tmp_tree([
          {"public/index.php", "<?php"},
          {"artisan", "#!/usr/bin/env php"},
          {"vendor/autoload.php", "<?php"},
          {".env", "APP_KEY=real-secret"},
          {".env.example", "APP_KEY="},
          {"node_modules/x/index.js", "x"},
          {"tests/Feature/XTest.php", "<?php"},
          {"bootstrap/cache/config.php", "<?php return [];"},
          {"storage/logs/laravel.log", "log"}
        ])

      assert :ok = Package.assemble(build(:laravel), root, staging(root))
      s = staging(root)
      assert File.exists?(Path.join(s, "vendor/autoload.php"))
      assert File.exists?(Path.join(s, "public/index.php"))
      assert File.exists?(Path.join(s, ".env.example"))
      refute File.exists?(Path.join(s, ".env"))
      refute File.exists?(Path.join(s, "node_modules"))
      refute File.exists?(Path.join(s, "bootstrap/cache/config.php"))
      refute File.exists?(Path.join(s, "storage/logs/laravel.log"))
      # writable dirs recreated
      assert File.dir?(Path.join(s, "storage/framework/views"))
      assert File.dir?(Path.join(s, "bootstrap/cache"))
    end

    # The composer.lock -> Alpine package mapping and its tests live in
    # opscenter-runtime (OpsCenter.Runtime.Toolchain.PHP, B-18).

    # B-5158: the PHP version comes from .tool-versions (default 8.4) and
    # picks Alpine's phpNN package set; asdf shims php (OpsCenter.Runtime).
    test "php_prefix/1: the pin picks the package set, 8.4 when unpinned" do
      assert Toolchain.php_prefix(tmp_tree([{".tool-versions", "php 8.3.36\n"}])) ==
               {:ok, "php83"}

      assert Toolchain.php_prefix(tmp_tree([{"composer.json", "{}"}])) == {:ok, "php84"}

      # B-18: composer.json names the PHP only when it names one minor line; a
      # range keeps the default, so a build never moves to the oldest PHP the
      # range allows.
      assert Toolchain.php_prefix(tmp_tree([{"composer.json", ~s({"require":{"php":"8.3.*"}})}])) ==
               {:ok, "php83"}

      assert Toolchain.php_prefix(tmp_tree([{"composer.json", ~s({"require":{"php":"^8.2"}})}])) ==
               {:ok, "php84"}

      assert Toolchain.php_prefix(
               tmp_tree([
                 {".tool-versions", "php 8.4\n"},
                 {"composer.json", ~s({"require":{"php":"8.3.*"}})}
               ])
             ) == {:ok, "php84"}

      assert {:error, msg} = Toolchain.php_prefix(tmp_tree([{".tool-versions", "php latest\n"}]))
      assert msg =~ "major.minor"
    end

    test "staged tools: php always, nodejs only with a package.json" do
      pins = %{"php" => "8.3", "nodejs" => "22.23.5", "erlang" => "28.5"}

      assert Toolchain.staged_pins(pins, tmp_tree([{"composer.json", "{}"}])) == %{"php" => "8.3"}

      assert Toolchain.staged_pins(pins, tmp_tree([{"package.json", "{}"}])) ==
               %{"php" => "8.3", "nodejs" => "22.23.5"}
    end
  end

  describe "php_plain" do
    test "excludes env.php constants config and .env; keeps index + vendor + .env.example" do
      root =
        tmp_tree([
          {"index.php", "<?php"},
          {"env.php", "<?php define('DB_PASSWORD', 'dev-secret');"},
          {".env", "APP_KEY=real-secret"},
          {".env.example", "APP_KEY="},
          {"vendor/autoload.php", "<?php"}
        ])

      assert :ok = Package.assemble(build(:php_plain), root, staging(root))
      s = staging(root)
      assert File.exists?(Path.join(s, "index.php"))
      assert File.exists?(Path.join(s, "vendor/autoload.php"))
      assert File.exists?(Path.join(s, ".env.example"))
      # env.php carries build-host DB credentials/defaults; the guest
      # prestart regenerates it from the env bundle. Never ship it.
      refute File.exists?(Path.join(s, "env.php"))
      refute File.exists?(Path.join(s, ".env"))
    end
  end

  describe "source version (B-7)" do
    defp git!(dir, args) do
      {out, 0} =
        System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@example.org" | args],
          cd: dir,
          stderr_to_stdout: true
        )

      out
    end

    defp repo_with_commits(n) do
      root = tmp_tree([{"README.md", "0"}])
      git!(root, ["init", "-q"])
      git!(root, ["add", "."])
      git!(root, ["commit", "-q", "-m", "c0"])

      for i <- 1..(n - 1)//1 do
        File.write!(Path.join(root, "README.md"), "#{i}")
        git!(root, ["commit", "-q", "-am", "c#{i}"])
      end

      root
    end

    defp version_file(root), do: Path.join(staging(root), ".opscenter/version")

    defp write_version(root) do
      File.mkdir_p!(staging(root))
      Package.write_version_file(build(:laravel), root, staging(root))
    end

    test "the nearest tag, without its v, lands in .opscenter/version" do
      root = repo_with_commits(1)
      git!(root, ["tag", "v2.12.0"])

      assert :ok = write_version(root)
      assert File.read!(version_file(root)) == "2.12.0\n"
    end

    test "a tag on a later commit is not the built commit's version" do
      root = repo_with_commits(1)
      git!(root, ["tag", "v1.0.0"])
      File.write!(Path.join(root, "README.md"), "later")
      git!(root, ["commit", "-q", "-am", "later"])
      git!(root, ["tag", "v1.1.0"])
      git!(root, ["checkout", "-q", "HEAD~1"])

      assert :ok = write_version(root)
      assert File.read!(version_file(root)) == "1.0.0\n"
    end

    test "no tag: no file" do
      root = repo_with_commits(1)

      assert :ok = write_version(root)
      refute File.exists?(version_file(root))
    end

    test "a tag name with unsafe characters: no file" do
      root = repo_with_commits(1)
      git!(root, ["tag", "v1$(reboot)"])

      assert :ok = write_version(root)
      refute File.exists?(version_file(root))
    end

    test "not a git repository: no file, no crash" do
      root = tmp_tree([{"README.md", "x"}])

      assert :ok = write_version(root)
      refute File.exists?(version_file(root))
    end
  end

  describe "guest packages manifest" do
    test "laravel defaults + project packages file union into .fusebox-packages" do
      root = tmp_tree([{"packages", "php84-redis\n# comment\nlibpq\n"}])
      staging = staging(root)
      File.mkdir_p!(staging)

      assert :ok = Package.write_packages_file(build(:laravel), root, staging)
      content = File.read!(Path.join(staging, ".fusebox-packages"))
      assert content =~ "php84-fpm"
      assert content =~ "nginx"
      assert content =~ "php84-redis"
      assert content =~ "libpq"
    end

    test "the guest gets the pinned PHP's packages (B-5158)" do
      root = tmp_tree([{".tool-versions", "php 8.3\n"}])
      staging = staging(root)
      File.mkdir_p!(staging)

      assert :ok = Package.write_packages_file(build(:laravel), root, staging)
      content = File.read!(Path.join(staging, ".fusebox-packages"))
      assert content =~ "php83-fpm"
      refute content =~ "php84"
    end

    test "laravel guest carries the extensions Laravel itself needs" do
      pkgs = Package.stack_packages(:laravel)

      for ext <- ~w(ctype dom fileinfo pdo session tokenizer pcntl posix) do
        assert "php84-#{ext}" in pkgs, "php84-#{ext} missing from the laravel guest"
      end
    end

    test "laravel guest manifest carries the lock's extensions, the root's included" do
      root =
        tmp_tree([
          {"composer.lock",
           Jason.encode!(%{
             "packages" => [%{"require" => %{"ext-exif" => "*", "ext-redis" => "*"}}],
             "platform" => %{"php" => "^8.4", "ext-intl" => "*"},
             "platform-dev" => %{"ext-xdebug" => "*"}
           })}
        ])

      staging = staging(root)
      File.mkdir_p!(staging)
      assert :ok = Package.write_packages_file(build(:laravel), root, staging)

      lines =
        root
        |> staging()
        |> Path.join(".fusebox-packages")
        |> File.read!()
        |> String.split("\n", trim: true)

      assert "php84-exif" in lines
      assert "php84-pecl-redis" in lines
      assert "php84-intl" in lines
      refute Enum.any?(lines, &String.contains?(&1, "xdebug"))
      assert "php84-fpm" in lines
      assert lines == Enum.uniq(lines)
    end

    test "every package name we install exists in Alpine" do
      # Checked against Alpine 3.21 and 3.22 (apk search -x) for php82, php83
      # and php84, 2026-12-22.
      suffixes = ~w(fpm bcmath bz2 calendar ctype curl dom exif fileinfo ftp gd gettext gmp
        iconv intl ldap mbstring mysqli mysqlnd opcache openssl pcntl pdo pdo_mysql pdo_pgsql
        pdo_sqlite pecl-apcu pecl-igbinary pecl-imagick pecl-redis pgsql phar posix session
        simplexml soap sockets sodium sqlite3 tokenizer xml xmlreader xmlwriter xsl zip)

      for prefix <- ~w(php82 php83 php84) do
        known = [prefix, "nginx", "openssl" | Enum.map(suffixes, &"#{prefix}-#{&1}")]

        all =
          Package.stack_packages(:laravel, prefix) ++
            Package.stack_packages(:php_plain, prefix) ++
            OpsCenter.Runtime.Toolchain.PHP.ext_package_names(prefix)

        assert Enum.reject(all, &(&1 in known)) == []
      end
    end

    test "nextjs defaults are musl nodejs + openssl; phoenix has none" do
      assert Package.stack_packages(:nextjs) == ["nodejs", "openssl"]
      assert Package.stack_packages(:phoenix) == []
    end
  end

  describe "nextjs" do
    test "standalone assembly: server at root, .next/static + public copied in" do
      root =
        tmp_tree([
          {".next/standalone/server.js", "// server"},
          {".next/standalone/node_modules/dep/index.js", "x"},
          {".next/static/chunks/a.js", "x"},
          {"public/robots.txt", "robots"}
        ])

      assert :ok = Package.assemble(build(:nextjs), root, staging(root))
      s = staging(root)
      assert File.exists?(Path.join(s, "server.js"))
      assert File.exists?(Path.join(s, ".next/static/chunks/a.js"))
      assert File.exists?(Path.join(s, "public/robots.txt"))
    end

    test "missing standalone output is an explicit error" do
      root = tmp_tree([{"package.json", "{}"}])

      assert {:error, :missing_next_standalone} =
               Package.assemble(build(:nextjs), root, staging(root))
    end

    # B-12: `prisma migrate deploy` needs the schema, the migrations and the
    # CLI with its engines in the guest; the standalone tree has none of them.
    test "Prisma schema, migrations and CLI ship with the artifact" do
      root =
        tmp_tree([
          {".next/standalone/server.js", "// server"},
          {".next/standalone/node_modules/@prisma/client/index.js", "client"},
          {"prisma/schema.prisma", "datasource db {}"},
          {"prisma/migrations/0001_init/migration.sql", "CREATE TABLE t (id int);"},
          {"prisma/migrations/migration_lock.toml", "provider = \"mysql\""},
          {"prisma/seed.ts", "dev only"},
          {"node_modules/prisma/build/index.js", "cli"},
          {"node_modules/prisma/package.json",
           ~s({"dependencies": {"@prisma/engines": "5"}, "optionalDependencies": {"fsevents": "2"}})},
          {"node_modules/@prisma/engines/package.json",
           ~s({"dependencies": {"@prisma/debug": "5", "@prisma/get-platform": "5"}})},
          {"node_modules/@prisma/engines/schema-engine-linux-musl-openssl-3.0.x", "bin"},
          {"node_modules/@prisma/debug/package.json", "{}"},
          {"node_modules/@prisma/get-platform/package.json",
           ~s({"dependencies": {"@prisma/debug": "5"}})},
          {"node_modules/unrelated/package.json", "{}"}
        ])

      assert :ok = Package.assemble(build(:nextjs), root, staging(root))
      s = staging(root)
      assert File.read!(Path.join(s, "prisma/schema.prisma")) == "datasource db {}"
      assert File.exists?(Path.join(s, "prisma/migrations/0001_init/migration.sql"))
      assert File.exists?(Path.join(s, "prisma/migrations/migration_lock.toml"))
      refute File.exists?(Path.join(s, "prisma/seed.ts"))
      assert File.exists?(Path.join(s, "node_modules/prisma/build/index.js"))

      assert File.exists?(
               Path.join(s, "node_modules/@prisma/engines/schema-engine-linux-musl-openssl-3.0.x")
             )

      # the CLI's dependency closure comes along (a missing optional one is skipped)
      assert File.exists?(Path.join(s, "node_modules/@prisma/debug/package.json"))
      assert File.exists?(Path.join(s, "node_modules/@prisma/get-platform/package.json"))
      refute File.exists?(Path.join(s, "node_modules/unrelated"))
      refute File.exists?(Path.join(s, "node_modules/fsevents"))

      # the standalone tree's own client is kept
      assert File.read!(Path.join(s, "node_modules/@prisma/client/index.js")) == "client"
    end

    # B-12: the host starts non-BEAM guests through /opt/app/bin/<slug> and
    # /opt/app/bin/migrate; the standalone tree has no bin/ of its own.
    test "the repository's bin/ ships with the artifact, modes kept" do
      root =
        tmp_tree([
          {".next/standalone/server.js", "// server"},
          {".next/standalone/bin/app", "traced copy"},
          {"bin/app", "#!/bin/sh\necho daemon\n"},
          {"bin/migrate", "#!/bin/sh\necho migrate\n"}
        ])

      File.chmod!(Path.join(root, "bin/app"), 0o755)
      File.chmod!(Path.join(root, "bin/migrate"), 0o644)

      assert :ok = Package.assemble(build(:nextjs), root, staging(root))
      s = staging(root)
      assert File.read!(Path.join(s, "bin/app")) == "#!/bin/sh\necho daemon\n"
      assert File.read!(Path.join(s, "bin/migrate")) == "#!/bin/sh\necho migrate\n"
      assert Bitwise.band(File.stat!(Path.join(s, "bin/app")).mode, 0o111) != 0
      assert Bitwise.band(File.stat!(Path.join(s, "bin/migrate")).mode, 0o111) == 0
    end

    test "an app without bin/ ships none" do
      root = tmp_tree([{".next/standalone/server.js", "// server"}])
      assert :ok = Package.assemble(build(:nextjs), root, staging(root))
      refute File.exists?(Path.join(staging(root), "bin"))
    end

    test "an app without Prisma ships no Prisma files" do
      root = tmp_tree([{".next/standalone/server.js", "// server"}])
      assert :ok = Package.assemble(build(:nextjs), root, staging(root))
      refute File.exists?(Path.join(staging(root), "prisma"))
      refute File.exists?(Path.join(staging(root), "node_modules/prisma"))
    end

    # B-12: bundled into dist/, @prisma/client looks for its engine next to
    # the BUILD tree's node_modules and fails in the guest.
    test "the queue worker bundle keeps Prisma external" do
      args = Package.queue_worker_esbuild_args("/out/dist/queue-worker.js")
      assert "--bundle" in args
      assert "--external:@prisma/client" in args
      assert "--external:.prisma/client" in args
      assert "--outfile=/out/dist/queue-worker.js" in args
    end

    # B-12/B-6: Next.js inlines NEXT_PUBLIC_* at build time; the project's
    # plain config is the only place a value can come from.
    test "npm run build gets the project's NEXT_PUBLIC_* config and nothing else" do
      b =
        build(:nextjs, %{
          "NEXT_PUBLIC_EXAMPLE_KEY" => "pk_test_example",
          "NEXT_PUBLIC_APP_URL" => "https://app.example.test",
          "NEXT_PUBLIC_EMPTY" => "",
          "NEXT_PUBLIC_PORT" => 3000,
          "NEXT_PUBLIC_RATIO" => 1.5,
          "db_engine" => "mysql",
          "EXAMPLE_SECRET_KEY" => "never",
          "next_public_lower" => "never"
        })

      assert {:ok, env} = BuildAgent.Profiles.Assets.nextjs_build_env(b)
      assert env["NEXT_PUBLIC_EXAMPLE_KEY"] == "pk_test_example"
      assert env["NEXT_PUBLIC_APP_URL"] == "https://app.example.test"
      assert env["NEXT_PUBLIC_EMPTY"] == ""
      assert env["NEXT_PUBLIC_PORT"] == "3000"
      assert env["NEXT_PUBLIC_RATIO"] == "1.5"
      refute Map.has_key?(env, "db_engine")
      refute Map.has_key?(env, "EXAMPLE_SECRET_KEY")
      refute Map.has_key?(env, "next_public_lower")
      assert env["SKIP_ENV_VALIDATION"] == "true"
      assert env["NEXT_TELEMETRY_DISABLED"] == "1"
      assert env["NODE_OPTIONS"] =~ "--max-old-space-size=4096"
    end

    test "a config key cannot override the build's own settings" do
      b =
        build(:nextjs, %{
          "NODE_OPTIONS" => "x",
          "NEXT_TELEMETRY_DISABLED" => "0",
          "SKIP_ENV_VALIDATION" => "false"
        })

      assert {:ok, env} = BuildAgent.Profiles.Assets.nextjs_build_env(b)
      assert env["NODE_OPTIONS"] =~ "--max-old-space-size"
      assert env["NEXT_TELEMETRY_DISABLED"] == "1"
      assert env["SKIP_ENV_VALIDATION"] == "true"
    end

    test "a NEXT_PUBLIC_ key with an unsafe name fails the build, naming the key" do
      for key <- ["NEXT_PUBLIC_", "NEXT_PUBLIC_BAD-NAME", "NEXT_PUBLIC_A B", "NEXT_PUBLIC_X\n"] do
        b = build(:nextjs, %{key => "public_example_value"})
        assert {:error, msg} = BuildAgent.Profiles.Assets.nextjs_build_env(b)
        assert msg =~ inspect(key)
        refute msg =~ "public_example_value"
      end
    end

    test "a NEXT_PUBLIC_ value that is not a string or number fails the build, naming the key" do
      for value <- [%{"a" => "example_inner"}, ["example_inner"], true, nil] do
        b = build(:nextjs, %{"NEXT_PUBLIC_EXAMPLE_KEY" => value})
        assert {:error, msg} = BuildAgent.Profiles.Assets.nextjs_build_env(b)
        assert msg =~ "NEXT_PUBLIC_EXAMPLE_KEY"
        assert msg =~ "string or number"
        refute msg =~ "example_inner"
      end
    end

    # B-6: build secrets are in every build command's env, npm run build
    # included, so a NEXT_PUBLIC_ secret would be inlined into the bundle.
    test "a NEXT_PUBLIC_ build secret fails the build, naming the key and never the value" do
      for secrets <- [
            %{"NEXT_PUBLIC_EXAMPLE_KEY" => "sk_example_secret_value"},
            %{NEXT_PUBLIC_EXAMPLE_KEY: "sk_example_secret_value"}
          ] do
        b =
          :nextjs
          |> build(%{"NEXT_PUBLIC_EXAMPLE_KEY" => "pk_example_public"})
          |> Map.put(:secrets, secrets)

        assert {:error, msg} = BuildAgent.Profiles.Assets.nextjs_build_env(b)
        assert msg =~ "NEXT_PUBLIC_EXAMPLE_KEY"
        assert msg =~ "browser bundle"
        refute msg =~ "sk_example_secret_value"
        refute msg =~ "pk_example_public"
      end

      b = Map.put(build(:nextjs), :secrets, %{"NEXT_PUBLIC_ONLY_SECRET" => "sk_example"})
      assert {:error, msg} = BuildAgent.Profiles.Assets.nextjs_build_env(b)
      assert msg =~ "NEXT_PUBLIC_ONLY_SECRET"
      refute msg =~ "sk_example"
    end

    test "a build secret without the prefix does not block the build" do
      b =
        :nextjs
        |> build(%{"NEXT_PUBLIC_EXAMPLE_KEY" => "pk_example"})
        |> Map.put(:secrets, %{"GITHUB_TOKEN" => "example_token"})

      assert {:ok, env} = BuildAgent.Profiles.Assets.nextjs_build_env(b)
      refute Map.has_key?(env, "GITHUB_TOKEN")
    end

    test "Assets.run fails a nextjs build on a bad public env before touching the tree" do
      b =
        :nextjs
        |> build(%{})
        |> Map.merge(%{
          project_slug: "example_app_b6_#{System.unique_integer([:positive])}",
          secrets: %{"NEXT_PUBLIC_EXAMPLE_KEY" => "sk_example"}
        })

      assert {:error, msg} = BuildAgent.Profiles.Assets.run(b)
      assert msg =~ "NEXT_PUBLIC_EXAMPLE_KEY"
      refute msg =~ "sk_example"
    end
  end

  # B-12: Prisma picks its engine from `openssl` on the BUILD machine. Without
  # the binary it silently builds the OpenSSL 1.1 engine, and the app fails
  # on its first query in the guest (Alpine, OpenSSL 3).
  describe "Verify.prisma_engines/1" do
    test "no Prisma, nothing to check" do
      assert :ok = Verify.prisma_engines(tmp_tree([{"package.json", "{}"}]))
    end

    test "the guest's engine present: ok" do
      root =
        tmp_tree([
          {"prisma/schema.prisma", "x"},
          {"node_modules/.prisma/client/libquery_engine-linux-musl-openssl-3.0.x.so.node", "e"},
          {"node_modules/.prisma/client/libquery_engine-linux-musl.so.node", "e"}
        ])

      assert :ok = Verify.prisma_engines(root)
    end

    test "only another platform's engine: a named error listing what was built" do
      root =
        tmp_tree([
          {"prisma/schema.prisma", "x"},
          {"node_modules/.prisma/client/libquery_engine-linux-musl.so.node", "e"}
        ])

      assert {:error, {:prisma_engine_mismatch, %{want: want, found: found}}} =
               Verify.prisma_engines(root)

      assert want == "linux-musl-openssl-3.0.x"
      assert found == ["linux-musl"]
    end

    test "a schema engine for another platform is refused too" do
      root =
        tmp_tree([
          {"prisma/schema.prisma", "x"},
          {"node_modules/.prisma/client/libquery_engine-linux-musl-openssl-3.0.x.so.node", "e"},
          {"node_modules/@prisma/engines/schema-engine-linux-musl", "e"}
        ])

      assert {:error, {:prisma_engine_mismatch, %{found: ["linux-musl"]}}} =
               Verify.prisma_engines(root)
    end

    test "a client generated elsewhere (custom output) is not guessed at" do
      assert :ok = Verify.prisma_engines(tmp_tree([{"prisma/schema.prisma", "x"}]))
    end
  end

  describe "flask" do
    test "entry resolution: config wins, then wsgi.py, then app.py" do
      root = tmp_tree([{"wsgi.py", "x"}, {"app.py", "y"}, {"web/main.py", "z"}])
      assert Verify.flask_entry_file(build(:flask), root) == "wsgi.py"

      assert Verify.flask_entry_file(build(:flask, %{"flask_app" => "web.main:app"}), root) ==
               "web/main.py"
    end

    test "source tree copied without __pycache__" do
      root =
        tmp_tree([
          {"app.py", "from flask import Flask"},
          {"__pycache__/app.cpython.pyc", "junk"}
        ])

      assert :ok = Package.assemble(build(:flask), root, staging(root))
      assert File.exists?(Path.join(staging(root), "app.py"))
      refute File.exists?(Path.join(staging(root), "__pycache__"))
    end
  end

  describe "Common.copy_tree!/3" do
    test "relative-ises absolute symlinks pointing inside the source tree" do
      root = tmp_tree([{"storage/app/public/file.txt", "hi"}])
      link = Path.join(root, "public_storage")
      File.ln_s!(Path.join(root, "storage/app/public"), link)

      dst = Path.join(root, "out")
      assert :ok = Common.copy_tree!(root, dst, exclude_dirs: [".git", "out"])
      assert File.read_link!(Path.join(dst, "public_storage")) == "storage/app/public"
    end

    # B-5164: a relative link resolves from its own directory, so a link
    # below the root must climb with "..".
    test "relative-ises an absolute link below the root from the link's own directory" do
      root = tmp_tree([{"storage/app/public/file.txt", "hi"}, {"public/index.php", "<?php"}])
      File.ln_s!(Path.join(root, "storage/app/public"), Path.join(root, "public/storage"))

      dst = Path.join(root, "out")
      assert :ok = Common.copy_tree!(root, dst, exclude_dirs: [".git", "out"])
      assert File.read_link!(Path.join(dst, "public/storage")) == "../storage/app/public"
      assert File.read!(Path.join(dst, "public/storage/file.txt")) == "hi"
    end
  end

  describe "Package.check_symlinks/1 (B-5164)" do
    test "passes a relative link with .. that stays inside the tree" do
      root = tmp_tree([{"storage/app/public/media/a.jpg", "x"}, {"public/index.php", "<?php"}])
      File.ln_s!("../storage/app/public/media", Path.join(root, "public/media"))

      assert :ok = Package.check_symlinks(root)
    end

    test "refuses an absolute link outside the tree and names it" do
      root = tmp_tree([{"public/index.php", "<?php"}])
      File.ln_s!("/nonexistent/dev-machine/media", Path.join(root, "public/media"))

      assert {:error, msg} = Package.check_symlinks(root)
      assert is_binary(msg)

      assert msg =~
               "public/media -> /nonexistent/dev-machine/media leaves the app tree; make it relative or remove it"
    end

    test "refuses a relative link that climbs out of the tree" do
      root = tmp_tree([{"public/index.php", "<?php"}])
      File.ln_s!("../../etc", Path.join(root, "public/up"))

      assert {:error, msg} = Package.check_symlinks(root)
      assert msg =~ "public/up -> ../../etc leaves the app tree"
    end

    test "refuses an absolute link even when its path happens to be inside the tree" do
      root = tmp_tree([{"storage/x", "x"}])
      File.ln_s!(Path.join(root, "storage"), Path.join(root, "abs"))

      assert {:error, msg} = Package.check_symlinks(root)
      assert msg =~ "abs -> "
    end

    test "names every offending link" do
      root = tmp_tree([{"a/keep", "x"}])
      File.ln_s!("/one", Path.join(root, "a/l1"))
      File.ln_s!("/two", Path.join(root, "l2"))

      assert {:error, msg} = Package.check_symlinks(root)
      assert msg =~ "a/l1 -> /one"
      assert msg =~ "l2 -> /two"
    end
  end
end
