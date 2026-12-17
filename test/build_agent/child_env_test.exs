defmodule BuildAgent.ChildEnvTest do
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  @parent %{
    "LANG" => "C.UTF-8",
    "TZ" => "UTC",
    "https_proxy" => "http://proxy:3128",
    "SSL_CERT_FILE" => "/etc/ssl/cert.pem",
    "OPS_CENTER_BUILD_TOKEN" => "t1",
    "HOST_DAEMON_TOKEN" => "t2",
    "CALLBACK_TOKEN" => "t3",
    "DEPLOY_KEY_APP_A" => "-----BEGIN",
    "POSTGRES_URL" => "postgres://x",
    "SOME_FUTURE_SECRET" => "s",
    "PATH" => "/usr/bin"
  }

  test "every inherited variable outside the allowlist is unset for the child" do
    unsets = BuildPipeline.inherited_env_unsets(@parent, ["PATH"]) |> Map.new()

    for k <- ~w(OPS_CENTER_BUILD_TOKEN HOST_DAEMON_TOKEN CALLBACK_TOKEN DEPLOY_KEY_APP_A
                POSTGRES_URL SOME_FUTURE_SECRET) do
      assert Map.fetch(unsets, k) == {:ok, nil}, "#{k} would leak into the build"
    end
  end

  test "locale, timezone, proxy and CA settings pass through" do
    unsets = BuildPipeline.inherited_env_unsets(@parent, []) |> Map.new()

    for k <- ~w(LANG TZ https_proxy SSL_CERT_FILE) do
      refute Map.has_key?(unsets, k), "#{k} should be inherited"
    end
  end

  test "variables the pipeline sets explicitly are not unset" do
    unsets = BuildPipeline.inherited_env_unsets(@parent, ["PATH"]) |> Map.new()
    refute Map.has_key?(unsets, "PATH")
  end
end
