defmodule BuildAgent.QueuePollerValidationTest do
  use ExUnit.Case, async: true

  alias BuildAgent.QueuePoller

  @payload %{
    "build_queue_id" => "q1",
    "project_slug" => "app_a",
    "source_branch" => "main",
    "source_ref" => "0123456789abcdef0123456789abcdef01234567",
    "repo_url" => "git@github.com:example-org/app_a.git",
    "target_servers" => ["node-a"]
  }

  test "a well-formed claim becomes build params" do
    assert {:ok, params} = QueuePoller.prepare(@payload)
    assert params.project_slug == "app_a"
    assert params.server_name == "node-a"
  end

  test "a claim with an option-shaped repo URL is refused before git sees it" do
    assert {:error, {:repo_url, _}} =
             QueuePoller.prepare(%{@payload | "repo_url" => "--upload-pack=touch /tmp/x"})
  end

  test "a claim with an option-shaped ref is refused" do
    assert {:error, {:source_ref, _}} =
             QueuePoller.prepare(%{@payload | "source_ref" => "--output=/root/.ssh/x"})
  end

  test "server_name has no deployment-specific default" do
    assert {:ok, params} = QueuePoller.prepare(Map.delete(@payload, "target_servers"))
    assert params.server_name == nil
  end

  describe "completion_outcome/1" do
    test "a registered artifact completes the queue row with its hash" do
      assert {:done, "abc123"} = QueuePoller.completion_outcome("abc123")
    end

    test "a build whose artifact never registered fails instead of reporting done" do
      assert {:failed, reason} = QueuePoller.completion_outcome(nil)
      assert reason =~ "artifact registration"
    end
  end
end
