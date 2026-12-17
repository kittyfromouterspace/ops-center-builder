defmodule BuildAgent.ArtifactKindTest do
  @moduledoc "B-120: extension → OpsCenter BuildArtifact kind mapping."
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  test "a tar.gz registration is a :tarball (VM assemble-on-host / bare-metal)" do
    assert BuildPipeline.artifact_kind_for("tar.gz") == "tarball"
  end

  test "anything else (incl. legacy ext4 / nil) is an :image (direct boot)" do
    assert BuildPipeline.artifact_kind_for("ext4") == "image"
    assert BuildPipeline.artifact_kind_for(nil) == "image"
  end
end
