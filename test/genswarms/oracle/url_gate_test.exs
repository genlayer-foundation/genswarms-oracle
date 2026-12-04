defmodule Genswarms.Oracle.UrlGateTest do
  use ExUnit.Case, async: true

  alias Genswarms.Oracle.{SourceBlocklist, UrlGate}

  @public_ip {93, 184, 216, 34}

  test "rejects private, local, documentation and mapped bogon hosts" do
    for {url, addresses, reason} <- [
          {"https://metadata.example/a", [{169, 254, 169, 254}],
           "host must resolve only to public addresses"},
          {"https://lan.example/a", [{192, 168, 1, 10}],
           "host must resolve only to public addresses"},
          {"https://ula.example/a", [{0xFD00, 0, 0, 0, 0, 0, 0, 1}],
           "host must resolve only to public addresses"},
          {"https://v6-linklocal.example/a", [{0xFE80, 0, 0, 0, 0, 0, 0, 1}],
           "host must resolve only to public addresses"},
          {"https://localhost.localdomain/a", [@public_ip], "host must be public"},
          {"https://printer.local/a", [@public_ip], "host must be public"},
          {"https://doc-v4.example/a", [{203, 0, 113, 7}],
           "host must resolve only to public addresses"},
          {"https://doc-v6.example/a", [{0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1}],
           "host must resolve only to public addresses"},
          {"https://mapped-metadata.example/a", [{0, 0, 0, 0, 0, 0xFFFF, 0xA9FE, 0xA9FE}],
           "host must resolve only to public addresses"}
        ] do
      assert UrlGate.gate_url(url, fn _host -> {:ok, addresses} end) == {:error, reason}
    end
  end

  test "one private answer among public ones is enough to reject (rebinding)" do
    assert {:error, _} =
             UrlGate.gate_url("https://mixed.example/a", fn _ ->
               {:ok, [@public_ip, {10, 0, 0, 1}]}
             end)
  end

  test "accepts a public https host and returns the address to pin" do
    assert {:ok, %{host: "example.com", address: @public_ip}} =
             UrlGate.gate_url("https://example.com/a", fn "example.com" -> {:ok, [@public_ip]} end)
  end

  test "scheme, port, userinfo" do
    ok = fn _ -> {:ok, [@public_ip]} end
    assert {:error, _} = UrlGate.gate_url("http://example.com/a", ok)
    assert {:error, _} = UrlGate.gate_url("https://example.com:8443/a", ok)
    assert {:error, _} = UrlGate.gate_url("https://user:pw@example.com/a", ok)
    assert {:error, _} = UrlGate.gate_url(nil, ok)
    assert {:ok, _} = UrlGate.gate_url("https://example.com:443/a", ok)
  end

  test "deny-list and domain pin" do
    ok = fn _ -> {:ok, [@public_ip]} end
    bl = SourceBlocklist.from_domains(["blocked.example"])
    assert {:error, _} = UrlGate.gate_url("https://news.blocked.example/a", ok, blocklist: bl)
    assert {:ok, _} = UrlGate.gate_url("https://example.com/a", ok, blocklist: bl)
    assert {:error, _} = UrlGate.gate_url("https://example.com/a", ok, domain: "example.org")
    assert {:ok, _} = UrlGate.gate_url("https://a.example.org/a", ok, domain: "example.org")
  end

  test "a DNS failure is a rejection" do
    assert {:error, "host did not resolve"} =
             UrlGate.gate_url("https://nx.example/a", fn _ -> {:error, :nxdomain} end)
  end
end
