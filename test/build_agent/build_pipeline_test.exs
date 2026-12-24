defmodule BuildAgent.BuildPipelineTest do
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  describe "mix_build_path/1 (the real sidecar build path)" do
    test "is /build/_build/<slug>/prod — on the sidecar, NOT <project>/_build/prod" do
      assert BuildPipeline.mix_build_path(%{project_slug: "big_app"}) ==
               "/build/_build/big_app/prod"

      # Regression guard for the cleanup-path bug (f32945b): cleanup must target
      # this, the same path build_env sets MIX_BUILD_PATH to, or release staging
      # + internal tarballs leak on the sidecar forever. The bug was reading the
      # in-project default; assert we're rooted on the sidecar cache instead.
      assert BuildPipeline.mix_build_path(%{project_slug: "big_app"}) =~ "/build/_build/"

      refute BuildPipeline.mix_build_path(%{project_slug: "big_app"}) =~
               "/build/big_app/_build"
    end

    # B-717: the whole point of the `prod` leaf. Mix's clean tasks glob
    # `Path.dirname(build_path) <> "/*/lib"` assuming the parent holds only this
    # project's environments. While every project compiled into
    # /build/_build/<slug>, that dirname was the SHARED /build/_build, so ONE
    # project's `mix deps.clean --unused` rm -rf'd every OTHER project's cached
    # app dirs (observed: 118 → 17 entries, cargo target included).
    test "its parent is private to the project — a sibling glob cannot escape it" do
      parent = Path.dirname(BuildPipeline.mix_build_path(%{project_slug: "big_app"}))

      assert parent == "/build/_build/big_app"

      refute parent == "/build/_build",
             "MIX_BUILD_PATH's parent must not be shared across projects (B-717)"

      # Everything a `<parent>/*/lib`-style glob can reach stays inside this slug.
      assert String.starts_with?(parent <> "/", "/build/_build/big_app/")

      for other <- ~w(ops_center build_agent other_app) do
        refute String.starts_with?("/build/_build/#{other}/", parent <> "/")
      end
    end
  end

  describe "B-716 — a stale-cache reset must never be `mix clean`" do
    test "the pipeline never shells out to `mix clean`" do
      source = File.read!("lib/build_agent/build_pipeline.ex")

      # `mix clean` is File.rm_rf("<build_path>/../*/lib/<app>") — it deletes the
      # app's whole build dir, including Rustler's cargo target dir
      # (Application.app_dir(otp_app, "native/<crate>"), which Rustler hard-sets
      # CARGO_TARGET_DIR to). That made every NIF project rebuild its crate tree
      # from scratch: ~28.5 min of a ~32 min build. Force the compile instead.
      refute source =~ ~s(["clean"]),
             "mix clean nukes the app build dir incl. the cargo target dir (B-716) — use `mix compile --force`"
    end
  end

  describe "stale_app?/2 (B-234 — force a fresh app compile only on a real SHA change)" do
    test "true only when both SHAs are known and differ" do
      assert BuildPipeline.stale_app?("aaaa1111", "bbbb2222")
    end

    test "false when the SHA is unchanged (keep the warm cache — no clean)" do
      refute BuildPipeline.stale_app?("aaaa1111", "aaaa1111")
    end

    test "false on first build (no prior marker)" do
      refute BuildPipeline.stale_app?(nil, "bbbb2222")
    end

    test "false when the current SHA is unknown (pull-mode / blank)" do
      refute BuildPipeline.stale_app?("aaaa1111", nil)
      refute BuildPipeline.stale_app?("aaaa1111", "")
      refute BuildPipeline.stale_app?("", "bbbb2222")
    end
  end

  describe "locked_git_sha/2 (gate the ops_center force-refresh on a real lock change)" do
    setup do
      dir = Path.join(System.tmp_dir!(), "ba-lock-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    defp write_lock(dir, body), do: File.write!(Path.join(dir, "mix.lock"), body)

    test "extracts the pinned sha for a git dep", %{dir: dir} do
      write_lock(dir, ~S"""
      %{
        "jason": {:hex, :jason, "1.4.4", "abc", :mix, [], "def", "jason"},
        "shared_lib": {:git, "git@github.com:example-org/shared_lib.git", "23bdd0d1f2a3b4c5d6e7f80910111213141516ab", [branch: "main"]},
      }
      """)

      assert BuildPipeline.locked_git_sha(dir, "shared_lib") ==
               "23bdd0d1f2a3b4c5d6e7f80910111213141516ab"
    end

    test "returns nil for a Hex (non-git) dep — never force-refresh those", %{dir: dir} do
      write_lock(dir, ~S"""
      %{"jason": {:hex, :jason, "1.4.4", "abc", :mix, [], "def", "jason"}}
      """)

      assert BuildPipeline.locked_git_sha(dir, "jason") == nil
    end

    test "returns nil when the dep is absent from the lock", %{dir: dir} do
      write_lock(dir, ~S"""
      %{"jason": {:hex, :jason, "1.4.4", "abc", :mix, [], "def", "jason"}}
      """)

      assert BuildPipeline.locked_git_sha(dir, "shared_lib") == nil
    end

    test "returns nil when mix.lock is missing (fail-safe → caller refreshes)", %{dir: dir} do
      assert BuildPipeline.locked_git_sha(dir, "shared_lib") == nil
    end
  end

  describe "git_insteadof_config/2 (private-dep URL routing)" do
    @org "example-org"

    test "routes every URL shape a mix dep can name a private repo with" do
      config = BuildPipeline.git_insteadof_config(["shared_lib"], @org)

      assert config =~ ~s([url "git@github-shared_lib:example-org/shared_lib.git"])

      # `github: "org/name"`: mix resolves this to the https URL with .git.
      assert config =~ "\tinsteadOf = https://github.com/example-org/shared_lib.git\n"

      # `git: "git@github.com:org/name.git"`. Unrouted, this reaches literal
      # github.com, where no identity is configured, and fails with
      # Permission denied (publickey). A deploy key cannot be shared across
      # repos ("key is already in use"), so the dep's own key is the only way in.
      assert config =~ "\tinsteadOf = git@github.com:example-org/shared_lib.git\n"

      # ssh:// spelling of the same thing.
      assert config =~ "\tinsteadOf = ssh://git@github.com/example-org/shared_lib.git\n"
    end

    test "B-5: rules carry .git so they cannot catch a longer repo name" do
      config = BuildPipeline.git_insteadof_config(["shared_lib"], @org)

      # git matches insteadOf by prefix: a bare `.../shared_lib` would also
      # rewrite `.../shared_lib_extra.git` to this repo's key.
      refute config =~ ~r/insteadOf = [^\n]*shared_lib\n/
    end

    test "emits one section per deploy key present, and nothing for none" do
      config = BuildPipeline.git_insteadof_config(["app_a", "shared_lib"], @org)

      assert config =~ ~s([url "git@github-app_a:example-org/app_a.git"])
      assert config =~ ~s([url "git@github-shared_lib:example-org/shared_lib.git"])
      assert length(String.split(config, "[url ")) == 3

      assert BuildPipeline.git_insteadof_config([], @org) == ""
    end

    test "writes no rewrites when no GitHub org is configured" do
      assert BuildPipeline.git_insteadof_config(["app_a"], nil) == ""
    end

    test "never installs a blanket github.com rule" do
      config = BuildPipeline.git_insteadof_config(["shared_lib", "app_a"], @org)

      # A catch-all (url."git@github.com:".insteadOf "https://github.com/") sends
      # PUBLIC git deps over ssh, where the VM has no identity, and hides
      # per-repo routing gaps behind whichever key github.com falls back to.
      refute config =~ ~s([url "git@github.com:"])
      refute config =~ "insteadOf = https://github.com/\n"
    end
  end

  describe "ssh_alias_block/3 (deploy-key host aliases)" do
    test "pins host keys instead of trusting the first key seen" do
      block =
        BuildPipeline.ssh_alias_block("/root/.ssh", "app_a", "/root/.ssh/known_hosts_pinned")

      assert block =~ "Host github-app_a\n"
      assert block =~ "IdentityFile /root/.ssh/deploy_key_app_a\n"
      assert block =~ "StrictHostKeyChecking yes\n"
      assert block =~ "UserKnownHostsFile /root/.ssh/known_hosts_pinned\n"
      refute block =~ "accept-new"
    end

    test "the pinned known_hosts carries GitHub's published host keys" do
      content = BuildPipeline.pinned_known_hosts()

      assert content =~
               "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"

      assert content =~ "github.com ecdsa-sha2-nistp256 "
      assert content =~ "github.com ssh-rsa "
    end

    test "regenerates old trust-on-first-use blocks and keeps other entries" do
      old =
        "Host example\n  HostName example.com\n" <>
          "\nHost github-app_a\n  HostName github.com\n  User git\n" <>
          "  IdentityFile /root/.ssh/deploy_key_app_a\n  StrictHostKeyChecking accept-new\n"

      new = BuildPipeline.ssh_config_with_aliases(old, "/root/.ssh", ["app_a"], "/kh")

      assert new =~ "Host example\n  HostName example.com\n"
      refute new =~ "accept-new"
      assert length(String.split(new, "Host github-app_a\n")) == 2
      assert new =~ "UserKnownHostsFile /kh\n"
    end

    test "operators can append host keys for other git servers" do
      Application.put_env(
        :build_agent,
        :extra_known_hosts,
        "git.example.com ssh-ed25519 AAAAexample"
      )

      on_exit(fn -> Application.delete_env(:build_agent, :extra_known_hosts) end)

      assert BuildPipeline.pinned_known_hosts() =~ "git.example.com ssh-ed25519 AAAAexample\n"
    end
  end

  describe "sandbox_spec/3" do
    test "the sandbox git config trusts the root-owned mirrors" do
      # git strips GIT_CONFIG_* from the environment when it starts upload-pack
      # for a local repository, so safe.directory has to come from a file:
      # "detected dubious ownership" stopped every build with a git dependency.
      dir = Path.join(System.tmp_dir!(), "ba_gc_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(dir) end)

      assert {:ok, path} = BuildPipeline.ensure_sandbox_gitconfig(dir)
      assert File.read!(path) =~ ~r/\[safe\]\s+directory = \*/
      assert {:ok, ^path} = BuildPipeline.ensure_sandbox_gitconfig(dir)
    end

    test "asdf finds the shared installs although the sandbox has its own HOME" do
      # asdf's data dir defaults to $HOME/.asdf. The sandbox points HOME at a
      # per-project directory, so every shim answered "unknown command: mix"
      # and no build got past deps.get.
      build = %{
        project_slug: "demo_site",
        source_ref: String.duplicate("a", 40),
        id: "b1",
        version: "0.1.0"
      }

      spec = BuildPipeline.sandbox_spec(build, "/build/demo_site", [{"MIX_ENV", "prod"}])

      assert {"ASDF_DATA_DIR", "/root/.asdf"} in spec.env
      assert "/root/.asdf" in spec.ro
      refute spec.home == "/root"
    end
  end

  describe "per-project toolchain (OpsCenter.Runtime.Toolchain)" do
    # B-1189 / 2026-10-13: a fresh cache could not bootstrap, because the
    # bootstrap looked for setup-toolchain.sh in the rootfs and it was not
    # there. asdf is now installed by `OpsCenter.Runtime.Toolchain.ensure_asdf/1`
    # (no script). And each repo builds under ITS `.tool-versions`, not the
    # pipeline's versions or a global file on the throwaway rootfs.
    setup do
      dir = Path.join(System.tmp_dir!(), "ba_tv_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      {:ok, dir: dir}
    end

    test "a repo's pins win over the pipeline defaults", %{dir: dir} do
      File.write!(Path.join(dir, ".tool-versions"), "erlang 27.3.4\nelixir 1.18.4-otp-27\n")

      pins = BuildPipeline.project_pins(dir)
      assert pins["erlang"] == "27.3.4"
      assert pins["elixir"] == "1.18.4-otp-27"
      # Unpinned tools fall back to the pipeline's own.
      assert is_binary(pins["nodejs"])
    end

    test "the env pins every tool and gives each Elixir its own MIX_HOME", %{dir: dir} do
      File.write!(
        Path.join(dir, ".tool-versions"),
        "erlang 27.3.4\nelixir 1.18.4-otp-27\nnodejs 20.11.1\n"
      )

      env = Map.new(BuildPipeline.toolchain_env(dir))

      assert env["ASDF_ERLANG_VERSION"] == "27.3.4"
      assert env["ASDF_ELIXIR_VERSION"] == "1.18.4-otp-27"
      assert env["ASDF_NODEJS_VERSION"] == "20.11.1"
      assert env["MIX_HOME"] == "/build/.mix/per-elixir/1.18.4-otp-27"
    end

    test "a repo that pins nothing builds under the pipeline defaults", %{dir: dir} do
      env = Map.new(BuildPipeline.toolchain_env(dir))

      assert is_binary(env["ASDF_ERLANG_VERSION"])
      assert is_binary(env["ASDF_ELIXIR_VERSION"])
      assert env["MIX_HOME"] == "/build/.mix/per-elixir/#{env["ASDF_ELIXIR_VERSION"]}"
    end

    test "PHP stacks always pin php (default 8.4); others do not (B-5158)", %{dir: dir} do
      assert BuildPipeline.project_pins(dir, :laravel)["php"] == "8.4"
      assert BuildPipeline.project_pins(dir, :php_plain)["php"] == "8.4"
      refute Map.has_key?(BuildPipeline.project_pins(dir, :phoenix), "php")

      File.write!(Path.join(dir, ".tool-versions"), "php 8.3.36\n")
      assert Map.new(BuildPipeline.toolchain_env(dir, :laravel))["ASDF_PHP_VERSION"] == "8.3.36"
    end

    test "a .tool-versions ABOVE the repo (e.g. /build's) is not the repo's", %{dir: dir} do
      File.write!(Path.join(dir, ".tool-versions"), "erlang 1.0-cache-root\n")
      repo = Path.join(dir, "some_project")
      File.mkdir_p!(repo)

      refute BuildPipeline.project_pins(repo)["erlang"] == "1.0-cache-root"
    end
  end
end
