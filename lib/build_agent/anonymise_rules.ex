defmodule BuildAgent.AnonymiseRules do
  @moduledoc """
  B-5263: the app's `.opscenter/anonymise.yml` at the built commit, which
  ops-center stores with the build to check that every personal column of
  the app's database has an anonymisation rule.

  Read from git's object store, not the checkout: a build step can't change
  what is reported, and a symlink (mode 120000) is refused rather than
  followed, so it can't point the agent at one of its own files. Capped at
  256 KiB, ops-center's limit. Never raises: the rules are metadata about
  the build, not part of producing it.
  """

  @path ".opscenter/anonymise.yml"
  @max_bytes 262_144
  @sha ~r/\A[0-9a-f]{7,64}\z/

  @spec read(Path.t(), String.t()) :: {:ok, String.t()} | :none | {:error, term()}
  def read(dir, sha) when is_binary(sha) do
    if Regex.match?(@sha, sha), do: do_read(dir, sha), else: {:error, :bad_sha}
  end

  def read(_dir, _sha), do: {:error, :bad_sha}

  defp do_read(dir, sha) do
    with {:ok, entry} <- git(dir, ["ls-tree", sha, "--", @path]) do
      case String.split(String.trim(entry), ~r/\s+/, parts: 4) do
        [] -> :none
        [""] -> :none
        ["100644", "blob", blob, _] -> blob_text(dir, blob)
        ["100755", "blob", blob, _] -> blob_text(dir, blob)
        _ -> {:error, :not_a_file}
      end
    end
  end

  defp blob_text(dir, blob) do
    with {:ok, size} <- git(dir, ["cat-file", "-s", blob]),
         {n, _} <- Integer.parse(String.trim(size)),
         true <- n <= @max_bytes || {:error, :too_large},
         {:ok, text} <- git(dir, ["cat-file", "blob", blob]) do
      {:ok, text}
    else
      :error -> {:error, :bad_size}
      {:error, _} = error -> error
    end
  end

  defp git(dir, args) do
    case System.cmd("git", args, cd: dir, stderr_to_stdout: false) do
      {out, 0} -> {:ok, out}
      {_out, code} -> {:error, {:git, code}}
    end
  rescue
    e -> {:error, {:git, Exception.message(e)}}
  end
end
