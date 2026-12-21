defmodule BuildAgent.SecureFile do
  @moduledoc """
  B-5127: write a secret file (deploy key, ssh config, `.netrc`) so its
  content is never in a file anyone else can read.

  `File.write!/2` followed by `File.chmod!/2` leaves the secret readable under
  the umask (usually 0644) until the chmod. The BEAM cannot pass a mode to
  `open(2)`, so instead:

  1. create an empty temp file next to the target, exclusively (an existing
     file or symlink of that name is an error, never followed);
  2. chmod it to the requested mode while it is still empty;
  3. write the content;
  4. rename it over the target (atomic, replaces the target whatever its
     mode was).

  The temp file is removed if any step fails, and the error is re-raised.
  """

  @doc """
  Write `content` to `path` with `:mode` (default `0o600`). `:before_rename`
  (tests) is called with the temp path after the content is written.
  """
  @spec write!(Path.t(), iodata(), keyword()) :: :ok
  def write!(path, content, opts \\ []) do
    mode = Keyword.get(opts, :mode, 0o600)
    before_rename = Keyword.get(opts, :before_rename, fn _tmp -> :ok end)

    tmp =
      Path.join(
        Path.dirname(path),
        ".#{Path.basename(path)}.tmp-#{System.unique_integer([:positive])}"
      )

    try do
      File.write!(tmp, "", [:exclusive])
      File.chmod!(tmp, mode)
      File.write!(tmp, content, [:append])
      before_rename.(tmp)
      File.rename!(tmp, path)
    rescue
      e ->
        File.rm(tmp)
        reraise e, __STACKTRACE__
    end

    :ok
  end
end
