defmodule BuildAgent.OpsCenterUrlTest do
  use ExUnit.Case, async: true

  alias BuildAgent.OpsCenterClient

  test "https and private-network http are acceptable transports" do
    assert :ok = OpsCenterClient.transport_check("https://ops.example.com")
    assert :ok = OpsCenterClient.transport_check("http://127.0.0.1:4000")
    assert :ok = OpsCenterClient.transport_check("http://10.1.2.3:4000")
    assert :ok = OpsCenterClient.transport_check("http://172.16.0.5:4000")
    assert :ok = OpsCenterClient.transport_check("http://192.168.1.12:4000")
    assert :ok = OpsCenterClient.transport_check("http://[fd00::1]:4000")
  end

  test "plaintext to a public address or a hostname is flagged" do
    assert {:warn, _} = OpsCenterClient.transport_check("http://203.0.113.5:4000")
    assert {:warn, _} = OpsCenterClient.transport_check("http://ops.example.com")
  end

  test "an unset URL is an error, not a hidden default" do
    assert {:error, :ops_center_url_not_configured} = OpsCenterClient.transport_check(nil)
    assert {:error, :ops_center_url_not_configured} = OpsCenterClient.transport_check("")
  end
end
