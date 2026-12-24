defmodule BuildAgent.InsteadofGitTest do
  @moduledoc """
  B-5: git matches `insteadOf` by prefix. These tests hand the generated
  config to real git (`git ls-remote --get-url` expands rewrites without any
  network), so a rule that catches another repo's URL fails here.
  """
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  @org "example-org"

  setup do
    dir = Path.join(System.tmp_dir!(), "insteadof-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp resolve(dir, names, url) do
    config = Path.join(dir, "gitconfig")
    File.write!(config, BuildPipeline.git_insteadof_config(names, @org))

    {out, 0} =
      System.cmd("git", ["ls-remote", "--get-url", url],
        cd: dir,
        env: [{"GIT_CONFIG_GLOBAL", config}, {"GIT_CONFIG_NOSYSTEM", "1"}]
      )

    String.trim(out)
  end

  defp shapes(repo),
    do: [
      "https://github.com/#{@org}/#{repo}.git",
      "git@github.com:#{@org}/#{repo}.git",
      "ssh://git@github.com/#{@org}/#{repo}.git"
    ]

  test "a key for `web` leaves `webapp` alone in every URL shape", %{dir: dir} do
    for url <- shapes("webapp") do
      assert resolve(dir, ["web"], url) == url
    end
  end

  test "a key for `web` routes `web` through its alias in every URL shape", %{dir: dir} do
    for url <- shapes("web") do
      assert resolve(dir, ["web"], url) == "git@github-web:#{@org}/web.git"
    end
  end

  test "with keys for both, each repo gets its own alias", %{dir: dir} do
    for url <- shapes("webapp") do
      assert resolve(dir, ["web", "webapp"], url) == "git@github-webapp:#{@org}/webapp.git"
    end

    for url <- shapes("web") do
      assert resolve(dir, ["web", "webapp"], url) == "git@github-web:#{@org}/web.git"
    end
  end

  test "a repo in another org is never rewritten", %{dir: dir} do
    url = "https://github.com/other-org/web.git"
    assert resolve(dir, ["web"], url) == url
  end
end
