defmodule BuildAgent.TagVerificationTest do
  @moduledoc """
  B-4874. Runs real git and ssh-keygen against throwaway keys and local repos:
  the behaviour under test is git's own signature check, so a mock would only
  restate our assumptions. No network.
  """
  use ExUnit.Case, async: true

  alias BuildAgent.TagVerification

  setup do
    root = Path.join(System.tmp_dir!(), "b4874-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    trusted = keypair!(root, "trusted")
    other = keypair!(root, "other")

    origin = Path.join(root, "origin")
    git!(root, ["init", "-q", "-b", "main", origin])
    git!(origin, ["config", "user.email", "test@example.com"])
    git!(origin, ["config", "user.name", "Test"])
    first = commit!(origin, "a.txt", "1")
    second = commit!(origin, "b.txt", "2")

    signers = ~s(releases@test namespaces="git" #{File.read!(trusted.pub) |> String.trim()}\n)

    {:ok,
     root: root,
     origin: origin,
     trusted: trusted,
     other: other,
     first: first,
     second: second,
     signers: signers}
  end

  test "a tag signed by a trusted key that names source_ref passes", ctx do
    signed_tag!(ctx.origin, "v1.0.0", ctx.second, ctx.trusted.key)
    work = clone!(ctx)

    assert {:ok, %{tag: "v1.0.0", signer: signer}} =
             TagVerification.verify(work, "v1.0.0", ctx.second, ctx.signers)

    assert signer == fingerprint!(ctx.trusted.pub)
  end

  test "the tag is fetched from origin, so a local tag of the same name does not count", ctx do
    signed_tag!(ctx.origin, "v1.0.0", ctx.second, ctx.trusted.key)
    work = clone!(ctx)
    # Replace the local tag with an unsigned one: verification must use origin's.
    git!(work, ["tag", "-f", "-a", "v1.0.0", "-m", "local", ctx.second])

    assert {:ok, %{tag: "v1.0.0"}} =
             TagVerification.verify(work, "v1.0.0", ctx.second, ctx.signers)
  end

  test "an annotated tag without a signature is refused", ctx do
    git!(ctx.origin, ["tag", "-a", "v1.0.0", "-m", "unsigned", ctx.second])
    work = clone!(ctx)

    assert {:error, :unsigned_tag} =
             TagVerification.verify(work, "v1.0.0", ctx.second, ctx.signers)
  end

  test "a lightweight tag is refused", ctx do
    git!(ctx.origin, ["tag", "v1.0.0", ctx.second])
    work = clone!(ctx)

    assert {:error, :unsigned_tag} =
             TagVerification.verify(work, "v1.0.0", ctx.second, ctx.signers)
  end

  test "a tag signed by a key that is not in the signers is refused", ctx do
    signed_tag!(ctx.origin, "v1.0.0", ctx.second, ctx.other.key)
    work = clone!(ctx)

    assert {:error, :bad_signature} =
             TagVerification.verify(work, "v1.0.0", ctx.second, ctx.signers)
  end

  test "a good tag on a different commit than source_ref is refused", ctx do
    signed_tag!(ctx.origin, "v1.0.0", ctx.first, ctx.trusted.key)
    work = clone!(ctx)

    assert {:error, :tag_mismatch} =
             TagVerification.verify(work, "v1.0.0", ctx.second, ctx.signers)
  end

  test "a tag missing on origin is refused", ctx do
    work = clone!(ctx)

    assert {:error, :tag_not_found} =
             TagVerification.verify(work, "v9.9.9", ctx.second, ctx.signers)
  end

  test "no signers means nothing can pass", ctx do
    signed_tag!(ctx.origin, "v1.0.0", ctx.second, ctx.trusted.key)
    work = clone!(ctx)

    assert {:error, :no_signers} = TagVerification.verify(work, "v1.0.0", ctx.second, "")
    assert {:error, :no_signers} = TagVerification.verify(work, "v1.0.0", ctx.second, nil)
  end

  test "a tag name that could be read as an option is refused", ctx do
    work = clone!(ctx)

    assert {:error, :invalid_tag} =
             TagVerification.verify(work, "--upload-pack=x", ctx.second, ctx.signers)

    assert {:error, :invalid_tag} =
             TagVerification.verify(work, "v1..2", ctx.second, ctx.signers)
  end

  describe "BuildPipeline.verify_source/2" do
    alias BuildAgent.BuildPipeline
    alias BuildAgent.BuildTracker

    test "a build that names no tag is untouched", ctx do
      build = %BuildTracker{id: "x", project_slug: "p", source_ref: ctx.second}
      assert {:ok, ^build} = BuildPipeline.verify_source(build, clone!(ctx))
    end

    test "a refused tag fails the build with the reason", ctx do
      git!(ctx.origin, ["tag", "-a", "v1.0.0", "-m", "unsigned", ctx.second])

      build = %BuildTracker{
        id: "x",
        project_slug: "p",
        source_ref: ctx.second,
        verify_tag: "v1.0.0",
        allowed_signers: ctx.signers
      }

      assert {:error, "release tag v1.0.0 refused: unsigned_tag"} =
               BuildPipeline.verify_source(build, clone!(ctx))
    end

    test "a release build without source_ref is refused", ctx do
      signed_tag!(ctx.origin, "v1.0.0", ctx.second, ctx.trusted.key)

      build = %BuildTracker{
        id: "x",
        project_slug: "p",
        verify_tag: "v1.0.0",
        allowed_signers: ctx.signers
      }

      assert {:error, "release tag v1.0.0 refused: tag_mismatch"} =
               BuildPipeline.verify_source(build, clone!(ctx))
    end

    test "an accepted tag records the signer on the tracked build", ctx do
      signed_tag!(ctx.origin, "v1.0.0", ctx.second, ctx.trusted.key)

      {:ok, build} =
        BuildTracker.create_build(%{
          project_slug: "p",
          branch: "v1.0.0",
          version: "1",
          repo_url: ctx.origin,
          deployment_id: nil,
          secrets: %{},
          source_ref: ctx.second,
          verify_tag: "v1.0.0",
          allowed_signers: ctx.signers
        })

      assert build.verify_tag == "v1.0.0"
      assert {:ok, updated} = BuildPipeline.verify_source(build, clone!(ctx))
      assert updated.tag_signer == fingerprint!(ctx.trusted.pub)
    end
  end

  # --- helpers ---

  defp keypair!(root, name) do
    key = Path.join(root, name)
    {_, 0} = System.cmd("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", name, "-f", key])
    %{key: key, pub: key <> ".pub"}
  end

  defp fingerprint!(pub) do
    {out, 0} = System.cmd("ssh-keygen", ["-l", "-f", pub])
    out |> String.split(" ") |> Enum.at(1)
  end

  defp signed_tag!(repo, tag, commit, key) do
    git!(repo, [
      "-c",
      "gpg.format=ssh",
      "-c",
      "user.signingkey=#{key}",
      "tag",
      "-s",
      tag,
      "-m",
      "release #{tag}",
      commit
    ])
  end

  defp clone!(ctx) do
    work = Path.join(ctx.root, "work-#{System.unique_integer([:positive])}")
    git!(ctx.root, ["clone", "-q", "--no-tags", ctx.origin, work])
    git!(work, ["config", "user.email", "test@example.com"])
    git!(work, ["config", "user.name", "Test"])
    work
  end

  defp commit!(dir, file, content) do
    File.write!(Path.join(dir, file), content)
    git!(dir, ["add", file])
    git!(dir, ["commit", "-q", "-m", "add #{file}"])
    git!(dir, ["rev-parse", "HEAD"]) |> String.trim()
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end
end
