defmodule BuildAgent.RepoUrlAliasTest do
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  test "github.com ssh URLs are routed to the project's deploy-key alias" do
    assert BuildPipeline.repo_url_with_alias("git@github.com:org/app.git", "app", true) ==
             "git@github-app:org/app.git"
  end

  test "an existing github-* alias in the stored URL is replaced too" do
    assert BuildPipeline.repo_url_with_alias("git@github-old_name:org/app.git", "app", true) ==
             "git@github-app:org/app.git"
  end

  test "no deploy key or non-GitHub URL: unchanged" do
    assert BuildPipeline.repo_url_with_alias("git@github.com:org/app.git", "app", false) ==
             "git@github.com:org/app.git"

    assert BuildPipeline.repo_url_with_alias("https://git.example.org/org/app.git", "app", true) ==
             "https://git.example.org/org/app.git"
  end
end
