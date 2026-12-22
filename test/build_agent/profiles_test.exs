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

    # B-5158: the PHP version comes from .tool-versions (default 8.4) and
    # picks Alpine's phpNN package set; asdf shims php (OpsCenter.Runtime).
    test "php_prefix/1: the pin picks the package set, 8.4 when unpinned" do
      assert Toolchain.php_prefix(tmp_tree([{".tool-versions", "php 8.3.36\n"}])) ==
               {:ok, "php83"}

      assert Toolchain.php_prefix(tmp_tree([{"composer.json", "{}"}])) == {:ok, "php84"}
      assert {:error, msg} = Toolchain.php_prefix(tmp_tree([{".tool-versions", "php latest\n"}]))
      assert msg =~ "major.minor"
    end

    test "packages follow the prefix, extensions included" do
      root =
        tmp_tree([
          {"composer.lock",
           Jason.encode!(%{
             "packages" => [%{"require" => %{"ext-redis" => "*"}}],
             "platform" => %{}
           })}
        ])

      pkgs = Toolchain.php_packages_for_lock(Path.join(root, "composer.lock"), "php83")
      assert "php83" in pkgs and "php83-pecl-redis" in pkgs and "php83-mbstring" in pkgs
      refute Enum.any?(pkgs, &String.starts_with?(&1, "php84"))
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
            Package.stack_packages(:php_plain, prefix) ++ Toolchain.ext_package_names(prefix)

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
