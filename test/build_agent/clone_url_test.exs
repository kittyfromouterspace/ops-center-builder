defmodule BuildAgent.CloneUrlTest do
  @moduledoc """
  B-5125: on a fresh builder VM the deploy key is not on disk yet when the
  clone URL is chosen. The clone URL must be chosen after the keys are
  materialized, or the first build of a private project clones the bare
  github.com URL (no identity, no pinned host key) and fails.
  """
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  setup do
    dir = Path.join(System.tmp_dir!(), "clone-url-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    opts = [
      ssh_dir: Path.join(dir, "ssh"),
      gitconfig: Path.join(dir, "gitconfig"),
      env: %{
        "DEPLOY_KEY_APP" =>
          "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\n"
      }
    ]

    %{opts: opts, build: %{repo_url: "git@github.com:org/app.git", project_slug: "app"}}
  end

  test "a key only in the environment still routes the first clone through its alias", ctx do
    refute File.exists?(Path.join(ctx.opts[:ssh_dir], "deploy_key_app"))

    assert BuildPipeline.clone_url(ctx.build, ctx.opts) == "git@github-app:org/app.git"

    assert File.exists?(Path.join(ctx.opts[:ssh_dir], "deploy_key_app"))
    config = File.read!(Path.join(ctx.opts[:ssh_dir], "config"))
    assert config =~ "Host github-app\n"
    assert config =~ "StrictHostKeyChecking yes"
    assert config =~ "UserKnownHostsFile #{Path.join(ctx.opts[:ssh_dir], "known_hosts_pinned")}"

    assert File.read!(Path.join(ctx.opts[:ssh_dir], "known_hosts_pinned")) =~
             "github.com ssh-ed25519 "
  end

  # B-5127: the key and the ssh config are secrets, 0600 from the first byte.
  test "the deploy key and the ssh config are 0600", ctx do
    BuildPipeline.clone_url(ctx.build, ctx.opts)

    for file <- ["deploy_key_app", "config"] do
      mode = Bitwise.band(File.stat!(Path.join(ctx.opts[:ssh_dir], file)).mode, 0o777)
      assert mode == 0o600, "#{file} is #{Integer.to_string(mode, 8)}"
    end
  end

  test "without a deploy key the URL is unchanged", ctx do
    opts = Keyword.put(ctx.opts, :env, %{})
    assert BuildPipeline.clone_url(ctx.build, opts) == "git@github.com:org/app.git"
  end

  # B-5: the https shape used to rely on the global prefix rewrite.
  for repo_url <- [
        "https://github.com/org/app.git",
        "https://github.com/org/app",
        "ssh://git@github.com/org/app.git",
        "git@github.com:org/app"
      ] do
    test "B-5: #{repo_url} with a key clones through the alias", ctx do
      build = %{ctx.build | repo_url: unquote(repo_url)}
      assert BuildPipeline.clone_url(build, ctx.opts) == "git@github-app:org/app.git"
    end
  end
end
