defmodule BuildAgent.CloneSourceTest do
  @moduledoc """
  B-4: a per-project GitHub token (`GITHUB_TOKEN_<SLUG>` on build_agent) as a
  stopgap clone credential when the deploy key can't be added yet. Scoped to
  exactly one repo URL, passed through git's environment, never on disk or argv.
  """
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  @token "github_pat_TESTONLY0123456789"
  @pem "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\n"

  setup do
    dir = Path.join(System.tmp_dir!(), "clone-source-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    %{
      opts: [ssh_dir: Path.join(dir, "ssh"), gitconfig: Path.join(dir, "gitconfig")],
      build: %{repo_url: "git@github.com:acme/webapp.git", project_slug: "webapp"}
    }
  end

  defp source(ctx, env, build \\ nil),
    do: BuildPipeline.clone_source(build || ctx.build, Keyword.put(ctx.opts, :env, env))

  defp config_pairs(env) do
    count = String.to_integer(env["GIT_CONFIG_COUNT"])

    for i <- 0..(count - 1),
        into: %{},
        do: {env["GIT_CONFIG_KEY_#{i}"], env["GIT_CONFIG_VALUE_#{i}"]}
  end

  test "a token without a deploy key clones over https with a header scoped to that repo", ctx do
    {url, env} = source(ctx, %{"GITHUB_TOKEN_WEBAPP" => @token})

    assert url == "https://github.com/acme/webapp.git"
    refute url =~ @token
    assert env["GIT_TERMINAL_PROMPT"] == "0"

    assert config_pairs(env) == %{
             "http.https://github.com/acme/webapp.git.extraHeader" =>
               "Authorization: Basic " <> Base.encode64("x-access-token:" <> @token)
           }
  end

  test "ssh:// and https:// repo forms normalise to the same https URL", ctx do
    for repo <- [
          "ssh://git@github.com/acme/webapp.git",
          "https://github.com/acme/webapp.git",
          "https://github.com/acme/webapp",
          "git@github.com:acme/webapp"
        ] do
      {url, _env} = source(ctx, %{"GITHUB_TOKEN_WEBAPP" => @token}, %{ctx.build | repo_url: repo})
      assert url == "https://github.com/acme/webapp.git", repo
    end
  end

  test "the deploy key wins over a token", ctx do
    {url, env} = source(ctx, %{"GITHUB_TOKEN_WEBAPP" => @token, "DEPLOY_KEY_WEBAPP" => @pem})

    assert url == "git@github-webapp:acme/webapp.git"
    assert env == %{}
  end

  test "with neither, the URL is unchanged and no env is added", ctx do
    assert source(ctx, %{}) == {"git@github.com:acme/webapp.git", %{}}
  end

  test "a blank token or another project's token is ignored", ctx do
    assert source(ctx, %{"GITHUB_TOKEN_WEBAPP" => "  \n"}) ==
             {"git@github.com:acme/webapp.git", %{}}

    assert source(ctx, %{"GITHUB_TOKEN_OTHER" => @token}) ==
             {"git@github.com:acme/webapp.git", %{}}
  end

  test "a slug with a dash reads the underscore form", ctx do
    {url, env} =
      source(ctx, %{"GITHUB_TOKEN_MY_APP" => @token}, %{ctx.build | project_slug: "my-app"})

    assert url == "https://github.com/acme/webapp.git"
    assert env["GIT_CONFIG_COUNT"] == "1"
  end

  test "a token is trimmed", ctx do
    {_url, env} = source(ctx, %{"GITHUB_TOKEN_WEBAPP" => @token <> "\n"})

    assert Map.values(config_pairs(env)) == [
             "Authorization: Basic " <> Base.encode64("x-access-token:" <> @token)
           ]
  end

  test "a non-GitHub repo never gets the token", ctx do
    build = %{ctx.build | repo_url: "git@gitlab.com:acme/webapp.git"}

    assert source(ctx, %{"GITHUB_TOKEN_WEBAPP" => @token}, build) ==
             {"git@gitlab.com:acme/webapp.git", %{}}
  end
end
