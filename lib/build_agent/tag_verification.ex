defmodule BuildAgent.TagVerification do
  @moduledoc """
  B-4874: build a release only from a tag signed by a key the installation
  trusts.

  A release is a signed git tag; nothing is shipped. The installation that
  builds it passes its own allowed-signers text (OpenSSH format, the same file
  as `release-signers`), and the build goes ahead only when all of this holds:

    * the tag exists on `origin` and is fetched fresh from there, so a local
      tag of the same name (a stale or edited clone) cannot stand in for it;
    * it is an annotated tag carrying an SSH signature (a lightweight tag, an
      unsigned one or a GPG-signed one is `:unsigned_tag`);
    * `git verify-tag` accepts the signature against the given signers only
      (`:bad_signature` otherwise);
    * the tag names exactly the commit being built (`:tag_mismatch`).

  Returns `{:ok, %{tag: tag, signer: "SHA256:…"}}` so the artifact can record
  who signed what it was built from.
  """

  require Logger

  @ssh_signature "-----BEGIN SSH SIGNATURE-----"

  @type error ::
          :invalid_tag
          | :no_signers
          | :tag_not_found
          | :unsigned_tag
          | :bad_signature
          | :tag_mismatch
          | {:git_failed, String.t()}

  @spec verify(Path.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, %{tag: String.t(), signer: String.t()}} | {:error, error()}
  def verify(repo_dir, tag, source_ref, allowed_signers) do
    ref = "refs/tags/" <> to_string(tag)

    with :ok <- valid_tag(tag),
         :ok <- have_signers(allowed_signers),
         :ok <- fetch_tag(repo_dir, ref),
         :ok <- ssh_signed_tag(repo_dir, ref),
         {:ok, signer} <- verify_signature(repo_dir, ref, allowed_signers),
         :ok <- names_commit(repo_dir, ref, source_ref) do
      {:ok, %{tag: tag, signer: signer}}
    end
  end

  # Refuse anything git could read as an option or a range, before it
  # reaches a command line.
  defp valid_tag(tag) when is_binary(tag) do
    if tag =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/ and not String.contains?(tag, "..") and
         not String.ends_with?(tag, ".lock") do
      :ok
    else
      {:error, :invalid_tag}
    end
  end

  defp valid_tag(_), do: {:error, :invalid_tag}

  defp have_signers(text) when is_binary(text) do
    if String.trim(text) == "", do: {:error, :no_signers}, else: :ok
  end

  defp have_signers(_), do: {:error, :no_signers}

  defp fetch_tag(dir, ref) do
    case git(dir, ["fetch", "--quiet", "--no-tags", "origin", "+#{ref}:#{ref}"]) do
      {_, 0} ->
        :ok

      {out, _} ->
        if out =~ "couldn't find remote ref",
          do: {:error, :tag_not_found},
          else: {:error, {:git_failed, String.trim(out)}}
    end
  end

  defp ssh_signed_tag(dir, ref) do
    with {"tag\n", 0} <- git(dir, ["cat-file", "-t", ref]),
         {body, 0} <- git(dir, ["cat-file", "tag", ref]),
         true <- String.contains?(body, @ssh_signature) do
      :ok
    else
      _ -> {:error, :unsigned_tag}
    end
  end

  defp verify_signature(dir, ref, allowed_signers) do
    file = Path.join(System.tmp_dir!(), "allowed-signers-#{System.unique_integer([:positive])}")

    try do
      File.write!(file, allowed_signers)
      File.chmod!(file, 0o600)

      case git(dir, ["-c", "gpg.ssh.allowedSignersFile=#{file}", "verify-tag", ref]) do
        {out, 0} ->
          case Regex.run(~r/ key (SHA256:[A-Za-z0-9+\/=]+)/, out) do
            [_, fingerprint] -> {:ok, fingerprint}
            _ -> {:error, :bad_signature}
          end

        {out, _} ->
          Logger.warning("TagVerification: #{ref} refused: #{String.trim(out)}")
          {:error, :bad_signature}
      end
    after
      File.rm(file)
    end
  end

  defp names_commit(dir, ref, source_ref) do
    case git(dir, ["rev-parse", "--verify", "--quiet", ref <> "^{commit}"]) do
      {sha, 0} ->
        if String.downcase(String.trim(sha)) == String.downcase(to_string(source_ref)),
          do: :ok,
          else: {:error, :tag_mismatch}

      _ ->
        {:error, :tag_mismatch}
    end
  end

  defp git(dir, args) do
    System.cmd("git", ["-c", "safe.directory=*" | args],
      cd: dir,
      stderr_to_stdout: true,
      env: [{"GIT_TERMINAL_PROMPT", "0"}]
    )
  end
end
