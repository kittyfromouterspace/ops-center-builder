defmodule BuildAgent.DeployKeyPemTest do
  @moduledoc """
  B-5116, B-5143: a deploy key stored through a single-line form field loses
  its line breaks (and a textarea sends CRLF); OpenSSH refuses both. The key
  file the build agent writes is repaired by the shared
  `OpsCenter.Runtime.SshKey` (whose own tests cover every shape).
  """
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  # Built at runtime from random bytes: no key material lives in the repo.
  defp good_key do
    label = "OPENSSH PRIVATE " <> "KEY"
    body = 400 |> :crypto.strong_rand_bytes() |> Base.encode64()
    lines = for <<chunk::binary-size(70) <- body>>, do: chunk
    rest = binary_part(body, length(lines) * 70, byte_size(body) - length(lines) * 70)
    lines = if rest == "", do: lines, else: lines ++ [rest]

    Enum.join(["-----BEGIN #{label}-----" | lines] ++ ["-----END #{label}-----"], "\n") <> "\n"
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "deploy-key-pem-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  for {shape, mangle} <- [
        {"collapsed", quote(do: &String.replace(&1, "\n", ""))},
        {"spaces for line breaks",
         quote(do: &String.replace(String.trim_trailing(&1), "\n", " "))},
        {"CRLF", quote(do: &String.replace(&1, "\n", "\r\n"))}
      ] do
    test "a #{shape} key from the environment is written repaired", %{dir: dir} do
      key = good_key()
      ssh_dir = Path.join(dir, "ssh")

      opts = [
        ssh_dir: ssh_dir,
        gitconfig: Path.join(dir, "gitconfig"),
        env: %{"DEPLOY_KEY_APP" => unquote(mangle).(key)}
      ]

      BuildPipeline.clone_url(
        %{repo_url: "git@github.com:org/app.git", project_slug: "app"},
        opts
      )

      assert File.read!(Path.join(ssh_dir, "deploy_key_app")) == key
    end
  end
end
