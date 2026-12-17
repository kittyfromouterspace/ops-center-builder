defmodule BuildAgent.ComposerInstallerTest do
  use ExUnit.Case, async: true

  alias BuildAgent.Profiles.Toolchain

  setup do
    dir = Path.join(System.tmp_dir!(), "composer_inst_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    installer = Path.join(dir, "composer-setup.php")
    File.write!(installer, "<?php echo 'installer';")
    %{installer: installer}
  end

  test "accepts an installer whose SHA-384 matches the published signature", %{
    installer: installer
  } do
    sig = :crypto.hash(:sha384, File.read!(installer)) |> Base.encode16(case: :lower)
    assert :ok = Toolchain.verify_composer_installer(installer, sig <> "\n")
    assert File.exists?(installer)
  end

  test "refuses and deletes an installer whose hash does not match", %{installer: installer} do
    assert {:error, :composer_installer_checksum_mismatch} =
             Toolchain.verify_composer_installer(installer, String.duplicate("0", 96))

    refute File.exists?(installer)
  end

  test "refuses a malformed signature", %{installer: installer} do
    assert {:error, :composer_installer_checksum_mismatch} =
             Toolchain.verify_composer_installer(installer, "<html>not a sig</html>")
  end
end
