defmodule BuildAgent.PipelineSandboxSpecTest do
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  @build %{id: "b1", project_slug: "demo_site", version: "1.0.0", secrets: %{}}

  test "writable: checkout, own _build cache, sandbox home and output dir only" do
    spec = BuildPipeline.sandbox_spec(@build, "/build/demo_site", [])

    assert "/build/demo_site" in spec.rw
    assert "/build/_build/demo_site" in spec.rw
    assert BuildPipeline.sandbox_home(@build) in spec.rw
    assert BuildPipeline.sandbox_out_dir(@build) in spec.rw

    refute "/build" in spec.rw
    refute "/build/releases" in spec.rw
    refute "/build/_build" in spec.rw
    refute Enum.any?(spec.rw, &String.starts_with?(&1, "/root"))
  end

  test "checkout .git is read-only over the writable checkout" do
    spec = BuildPipeline.sandbox_spec(@build, "/build/demo_site", [])
    assert spec.ro_over == ["/build/demo_site/.git"]
  end

  test "toolchains, git mirrors and the trusted dir are read-only" do
    spec = BuildPipeline.sandbox_spec(@build, "/build/demo_site", [])

    for dir <- [
          "/root/.asdf",
          "/build/.mix",
          "/build/.cargo",
          "/build/.rustup",
          "/build/tools",
          "/build/_gitmirror",
          BuildPipeline.sandbox_trusted_dir(@build)
        ] do
      assert dir in spec.ro, "#{dir} should be read-only"
      refute dir in spec.rw
    end
  end

  test "sandbox dirs are per project" do
    other = %{@build | project_slug: "other"}

    refute BuildPipeline.sandbox_home(@build) == BuildPipeline.sandbox_home(other)
    refute BuildPipeline.sandbox_out_dir(@build) == BuildPipeline.sandbox_out_dir(other)
  end

  test "the build env is passed through, with the git mirror config" do
    spec = BuildPipeline.sandbox_spec(@build, "/build/demo_site", [{"MIX_ENV", "prod"}])
    env = Map.new(spec.env)

    assert env["MIX_ENV"] == "prod"
    assert env["GIT_ALLOW_PROTOCOL"] == "file:https"
  end
end
