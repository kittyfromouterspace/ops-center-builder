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

    test "composer.lock ext requirements map to apk packages, unknown exts skipped" do
      root =
        tmp_tree([
          {"composer.lock",
           Jason.encode!(%{
             "packages" => [
               %{"require" => %{"ext-intl" => "*", "ext-gd" => "*", "ext-unknownthing" => "*"}}
             ]
           })}
        ])

      pkgs = Toolchain.php_packages_for_lock(Path.join(root, "composer.lock"))
      assert "php84-intl" in pkgs
      assert "php84-gd" in pkgs
      assert "php84" in pkgs
      refute Enum.any?(pkgs, &String.contains?(&1, "unknownthing"))
    end

    test "the root's ext requirements (lock platform) map too" do
      root =
        tmp_tree([
          {"composer.lock",
           Jason.encode!(%{"packages" => [], "platform" => %{"ext-intl" => "*", "php" => "^8.4"}})}
        ])

      assert "php84-intl" in Toolchain.php_packages_for_lock(Path.join(root, "composer.lock"))
    end

    # B-5157: Alpine's php84 installs only `php84`; the `php` command comes
    # from php83. Composer, lint and composer scripts all run `php`.
    test "links php to php84 when only php84 is installed" do
      root = tmp_tree([{"usr/bin/php84", "#!/bin/sh\n"}])
      src = Path.join(root, "usr/bin")
      link_dir = Path.join(root, "usr/local/bin")

      assert :ok = Toolchain.link_php(src, link_dir)
      link = Path.join(link_dir, "php")
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(link)
      assert File.read_link!(link) == Path.join(src, "php84")
    end

    test "leaves an existing php alone" do
      root = tmp_tree([{"usr/bin/php84", "84"}, {"usr/bin/php", "83"}])
      link_dir = Path.join(root, "usr/local/bin")

      assert :ok = Toolchain.link_php(Path.join(root, "usr/bin"), link_dir)
      refute File.exists?(Path.join(link_dir, "php"))
    end

    test "does nothing without php84" do
      root = tmp_tree([{"usr/bin/true", ""}])
      link_dir = Path.join(root, "usr/local/bin")

      assert :ok = Toolchain.link_php(Path.join(root, "usr/bin"), link_dir)
      refute File.exists?(Path.join(link_dir, "php"))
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
      # Checked against Alpine 3.22 (apk search -x), 2026-12-21.
      known = ~w(php84 php84-fpm php84-bcmath php84-bz2 php84-calendar php84-ctype php84-curl
        php84-dom php84-exif php84-fileinfo php84-ftp php84-gd php84-gettext php84-gmp
        php84-iconv php84-intl php84-ldap php84-mbstring php84-mysqli php84-mysqlnd
        php84-opcache php84-openssl php84-pcntl php84-pdo php84-pdo_mysql php84-pdo_pgsql
        php84-pdo_sqlite php84-pecl-apcu php84-pecl-igbinary php84-pecl-imagick
        php84-pecl-redis php84-pgsql php84-phar php84-posix php84-session php84-simplexml
        php84-soap php84-sockets php84-sodium php84-sqlite3 php84-tokenizer php84-xml
        php84-xmlreader php84-xmlwriter php84-xsl php84-zip nginx openssl)

      all =
        Package.stack_packages(:laravel) ++
          Package.stack_packages(:php_plain) ++ Toolchain.ext_package_names()

      assert Enum.reject(all, &(&1 in known)) == []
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
  end
end
