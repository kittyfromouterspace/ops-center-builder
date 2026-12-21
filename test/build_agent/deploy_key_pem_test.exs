defmodule BuildAgent.DeployKeyPemTest do
  @moduledoc """
  B-5116: a deploy key stored through a single-line form field loses its line
  breaks (and a textarea sends CRLF); OpenSSH refuses both. The build agent
  repairs the PEM shape before writing the key file.
  """
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  # Built at runtime from random bytes: no key material lives in the repo.
  defp good_key do
    label = "OPENSSH PRIVATE " <> "KEY"
    body = :crypto.strong_rand_bytes(400) |> Base.encode64()
    lines = for <<chunk::binary-size(70) <- body>>, do: chunk
    rest = binary_part(body, length(lines) * 70, byte_size(body) - length(lines) * 70)
    lines = if rest == "", do: lines, else: lines ++ [rest]

    Enum.join(["-----BEGIN #{label}-----" | lines] ++ ["-----END #{label}-----"], "\n") <> "\n"
  end

  test "a well-formed key comes out byte for byte the same" do
    key = good_key()
    assert BuildPipeline.normalize_pem(key) == key
  end

  test "a key whose line breaks were stripped is re-wrapped" do
    key = good_key()
    assert BuildPipeline.normalize_pem(String.replace(key, "\n", "")) == key
  end

  test "a key with spaces where the line breaks were is re-wrapped" do
    key = good_key()

    assert BuildPipeline.normalize_pem(key |> String.trim_trailing() |> String.replace("\n", " ")) ==
             key
  end

  test "CRLF line endings become LF" do
    key = good_key()
    assert BuildPipeline.normalize_pem(String.replace(key, "\n", "\r\n")) == key
  end

  test "a missing final newline is added" do
    key = good_key()
    assert BuildPipeline.normalize_pem(String.trim_trailing(key)) == key
  end

  test "a value with no PEM block only has its line endings normalised" do
    assert BuildPipeline.normalize_pem("not a key\r\nsecond line") == "not a key\nsecond line\n"
  end
end
