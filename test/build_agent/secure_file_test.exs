defmodule BuildAgent.SecureFileTest do
  @moduledoc """
  B-5127: secret files (deploy keys, ssh config, .netrc) are never readable
  by anyone else, not even for the moment between write and chmod.
  """
  use ExUnit.Case, async: true

  alias BuildAgent.SecureFile

  setup do
    dir = Path.join(System.tmp_dir!(), "secure-file-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, path: Path.join(dir, "deploy_key_app")}
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  test "the file ends up 0600 with the content", %{path: path} do
    SecureFile.write!(path, "secret\n")
    assert File.read!(path) == "secret\n"
    assert mode(path) == 0o600
  end

  test "the content is only ever in a 0600 file", %{path: path} do
    test = self()

    SecureFile.write!(path, "secret\n",
      before_rename: fn tmp ->
        send(test, {:tmp, tmp, Bitwise.band(File.stat!(tmp).mode, 0o777), File.read!(tmp)})
      end
    )

    assert_received {:tmp, tmp, 0o600, "secret\n"}
    assert Path.dirname(tmp) == Path.dirname(path)
    refute File.exists?(tmp)
  end

  test "an existing world-readable target is replaced by a 0600 file", %{path: path} do
    File.write!(path, "old")
    File.chmod!(path, 0o644)

    SecureFile.write!(path, "new")
    assert File.read!(path) == "new"
    assert mode(path) == 0o600
  end

  test "no temp file is left behind", %{dir: dir, path: path} do
    SecureFile.write!(path, "a")
    SecureFile.write!(path, "b")
    assert File.ls!(dir) == ["deploy_key_app"]
  end

  test "a failed write leaves no temp file and raises", %{dir: dir, path: path} do
    assert_raise RuntimeError, fn ->
      SecureFile.write!(path, "secret", before_rename: fn _ -> raise "boom" end)
    end

    assert File.ls!(dir) == []
  end

  test "the given mode is used", %{path: path} do
    SecureFile.write!(path, "x", mode: 0o640)
    assert mode(path) == 0o640
  end
end
