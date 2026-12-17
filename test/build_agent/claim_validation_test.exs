defmodule BuildAgent.ClaimValidationTest do
  use ExUnit.Case, async: true

  alias BuildAgent.ClaimValidation

  @valid %{
    project_slug: "app_a",
    branch: "main",
    source_ref: "0123456789abcdef0123456789abcdef01234567",
    repo_url: "git@github.com:example-org/app_a.git"
  }

  test "accepts a well-formed claim" do
    assert :ok = ClaimValidation.validate(@valid)
    assert :ok = ClaimValidation.validate(%{@valid | source_ref: nil})
    assert :ok = ClaimValidation.validate(%{@valid | branch: "release/v1.2-rc.1"})
    assert :ok = ClaimValidation.validate(%{@valid | repo_url: "https://github.com/o/r.git"})
    assert :ok = ClaimValidation.validate(%{@valid | repo_url: "ssh://git@git.example.com/o/r"})
  end

  test "refuses repo URLs that git would read as options or unsafe transports" do
    for url <- [
          "--upload-pack=touch /tmp/pwn",
          "-oProxyCommand=id",
          "ext::sh -c id",
          "file:///etc",
          "/srv/repos/x.git",
          "http://github.com/o/r.git",
          "git@github.com:o/r.git --upload-pack=x",
          "https://github.com/o/r.git\nx",
          nil
        ] do
      assert {:error, {:repo_url, _}} = ClaimValidation.validate(%{@valid | repo_url: url}),
             "accepted #{inspect(url)}"
    end
  end

  test "refuses branch and ref names that are options or invalid refs" do
    for ref <- ["--output=/root/x", "-b", "a..b", "x y", "main.lock", "a\nb", "", "@{-1}", "a~1"] do
      assert {:error, {:branch, _}} = ClaimValidation.validate(%{@valid | branch: ref}),
             "branch accepted #{inspect(ref)}"
    end

    for ref <- ["--output=/root/x", "HEAD;id", "a..b"] do
      assert {:error, {:source_ref, _}} = ClaimValidation.validate(%{@valid | source_ref: ref}),
             "source_ref accepted #{inspect(ref)}"
    end
  end

  test "refuses slugs that are not plain identifiers" do
    for slug <- ["../etc", "a/b", "-rf", "", "A B", nil, String.duplicate("a", 64)] do
      assert {:error, {:project_slug, _}} =
               ClaimValidation.validate(%{@valid | project_slug: slug}),
             "slug accepted #{inspect(slug)}"
    end
  end
end
