defmodule BuildAgent.BuildTrackerClaimTest do
  # B-5153: a claimed build keeps every field the claim carried. The tracker
  # used to drop `stack` and `config`, so a Laravel build ran `mix deps.get`.
  use ExUnit.Case, async: false

  alias BuildAgent.BuildTracker
  alias BuildAgent.Profiles.Common
  alias BuildAgent.QueuePoller

  @payload %{
    "build_queue_id" => "q-5153",
    "project_slug" => "app_php",
    "project_id" => "00000000-0000-0000-0000-000000000001",
    "source_branch" => "staging",
    "source_ref" => "0123456789abcdef0123456789abcdef01234567",
    "repo_url" => "git@github.com:example-org/app_php.git",
    "target_servers" => ["node-a", "node-b"],
    "vm_ip" => "10.0.0.20",
    "domain" => "test.example.org",
    "domains" => ["www.test.example.org"],
    "health_path" => "/health",
    "memory_mb" => 1024,
    "cpu_units" => 2,
    "disk_size_mb" => 4096,
    "port" => 8080,
    "release_name" => "app_php",
    "network_id" => 2,
    "project_type" => "standard",
    "stack" => "laravel",
    "config" => %{"db_engine" => "mysql", "APP_NAME" => "Example"}
  }

  # Params that the tracker deliberately transforms rather than copies.
  @transformed [:deploy_mode, :project_type]

  test "a laravel claim keeps its stack and config through the tracker" do
    assert {:ok, params} = QueuePoller.prepare(@payload)
    {:ok, build} = BuildTracker.create_build(params)

    assert build.stack == :laravel
    assert build.config == %{"db_engine" => "mysql", "APP_NAME" => "Example"}
    refute Common.elixir_stack?(build)
  end

  test "every claim param that is a build field arrives unchanged" do
    assert {:ok, params} = QueuePoller.prepare(@payload)
    {:ok, build} = BuildTracker.create_build(params)

    fields = build |> Map.from_struct() |> Map.keys() |> MapSet.new()

    dropped =
      for {key, value} <- params,
          key in fields,
          key not in @transformed,
          Map.fetch!(build, key) != value,
          do: {key, value, Map.fetch!(build, key)}

    assert dropped == [], "the tracker dropped or changed: #{inspect(dropped)}"
  end
end
