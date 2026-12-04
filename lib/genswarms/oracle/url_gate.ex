defmodule Genswarms.Oracle.UrlGate do
  @moduledoc """
  The single SSRF gate for user- or agent-supplied URLs (A9). Anything in a swarm that
  fetches or forwards an external URL calls `gate_url/3` first, never a local fork.

  Rules: `https` only, default port, no userinfo, no local host names, host not on the
  deny-list (when given), optional domain pin, and **every** DNS answer must be a public
  address (IPv4 and IPv6 bogons, IPv4-mapped IPv6 included). The returned `:address` is
  the one to connect to (pin it, e.g. curl `--resolve`) so a second lookup cannot be
  rebound to a private address.
  """

  alias Genswarms.Oracle.SourceBlocklist

  import Bitwise

  @doc """
  Options:

    * `blocklist:` — a `%SourceBlocklist{}`; listed hosts are rejected
    * `domain:` — host must equal the domain or be a subdomain of it
    * `subject:` — name used in the fallback error message (default `"url"`)

  `resolver` is `fn host -> {:ok, [ip_tuple]} | {:error, reason} end`
  (`&resolve_host/1` in production).

  Returns `{:ok, %{url, host, address}}` | `{:error, reason_string}`.
  """
  def gate_url(url, resolver, opts \\ [])

  def gate_url(url, resolver, opts) when is_binary(url) do
    with %URI{scheme: scheme, host: host} = uri when is_binary(host) and host != "" <-
           URI.parse(url),
         :ok <- require_https_scheme(scheme),
         :ok <- reject_userinfo(uri),
         :ok <- require_default_https_port(uri),
         host <- String.downcase(host),
         :ok <- require_host_matches_domain(host, Keyword.get(opts, :domain)),
         :ok <- reject_local_hostname(host),
         :ok <- require_unblocked_host(host, Keyword.get(opts, :blocklist)),
         {:ok, addresses} <- resolver.(host),
         :ok <- require_public_addresses(addresses) do
      {:ok, %{url: normalize_url_host(uri, host), host: host, address: hd(addresses)}}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, _reason} -> {:error, "host did not resolve"}
      _ -> {:error, "#{Keyword.get(opts, :subject, "url")} must be a public https URL"}
    end
  rescue
    _ -> {:error, "#{Keyword.get(opts, :subject, "url")} must be a public https URL"}
  end

  def gate_url(_url, _resolver, opts),
    do: {:error, "#{Keyword.get(opts, :subject, "url")} must be a public https URL"}

  @doc "System DNS lookup over IPv4 and IPv6."
  def resolve_host(host) do
    host_chars = String.to_charlist(host)

    addresses =
      [:inet, :inet6]
      |> Enum.flat_map(fn family ->
        case :inet.getaddrs(host_chars, family) do
          {:ok, addrs} -> addrs
          {:error, _} -> []
        end
      end)
      |> Enum.uniq()

    if addresses == [], do: {:error, "host did not resolve"}, else: {:ok, addresses}
  end

  @doc "Address formatted for curl `--resolve` (IPv6 bracketed)."
  def format_resolve_address({a, b, c, d}), do: "#{a}.#{b}.#{c}.#{d}"

  def format_resolve_address({_a, _b, _c, _d, _e, _f, _g, _h} = address),
    do: "[" <> (address |> :inet.ntoa() |> to_string()) <> "]"

  @doc "True when the address is publicly routable (see the bogon table in the source)."
  # Deliberately over-broad: a fetch gate prefers a false negative over an SSRF miss.
  # 192.0.0.0/16 covers TEST-NET-1 and protocol assignments; 192.88.0.0/16 the 6to4
  # relay; a >= 224 multicast, reserved and limited broadcast.
  def public_address?({a, b, c, _d}) do
    cond do
      a == 0 -> false
      a == 10 -> false
      a == 100 and b in 64..127 -> false
      a == 127 -> false
      a == 169 and b == 254 -> false
      a == 172 and b in 16..31 -> false
      a == 192 and b == 168 -> false
      a == 192 and b in [0, 88] -> false
      a == 198 and b in [18, 19] -> false
      a == 198 and b == 51 and c == 100 -> false
      a == 203 and b == 0 and c == 113 -> false
      a >= 224 -> false
      true -> true
    end
  end

  def public_address?({0, 0, 0, 0, 0, 0, 0, 1}), do: false
  def public_address?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  def public_address?({0, 0, 0, 0, 0, 0xFFFF, a, b}), do: public_address?(ipv4_mapped(a, b))
  def public_address?({a, _b, _c, _d, _e, _f, _g, _h}) when (a &&& 0xFE00) == 0xFC00, do: false
  def public_address?({a, _b, _c, _d, _e, _f, _g, _h}) when (a &&& 0xFFC0) == 0xFE80, do: false
  def public_address?({a, _b, _c, _d, _e, _f, _g, _h}) when (a &&& 0xFF00) == 0xFF00, do: false
  def public_address?({0x2001, 0x0DB8, _c, _d, _e, _f, _g, _h}), do: false
  def public_address?({_a, _b, _c, _d, _e, _f, _g, _h}), do: true
  def public_address?(_), do: false

  defp require_https_scheme("https"), do: :ok
  defp require_https_scheme(_), do: {:error, "URL must use https"}

  defp reject_userinfo(%URI{userinfo: nil}), do: :ok
  defp reject_userinfo(%URI{userinfo: ""}), do: :ok
  defp reject_userinfo(_), do: {:error, "URL userinfo is not allowed"}

  defp require_default_https_port(%URI{port: nil}), do: :ok
  defp require_default_https_port(%URI{port: 443}), do: :ok
  defp require_default_https_port(_), do: {:error, "URL must use the default https port"}

  defp require_unblocked_host(_host, nil), do: :ok

  defp require_unblocked_host(host, blocklist) do
    cond do
      SourceBlocklist.normalize_domain(host) == "" -> :ok
      SourceBlocklist.allowed?(blocklist, host) -> :ok
      true -> {:error, "source domain is blocked"}
    end
  end

  defp require_host_matches_domain(_host, nil), do: :ok

  defp require_host_matches_domain(host, domain) do
    if host == domain or String.ends_with?(host, "." <> domain),
      do: :ok,
      else: {:error, "URL host must match domain #{domain}"}
  end

  defp reject_local_hostname(host) do
    cond do
      host in ["localhost", "localhost.localdomain"] -> {:error, "host must be public"}
      String.ends_with?(host, ".localhost") -> {:error, "host must be public"}
      String.ends_with?(host, ".local") -> {:error, "host must be public"}
      true -> :ok
    end
  end

  defp require_public_addresses(addresses) do
    if is_list(addresses) and addresses != [] and Enum.all?(addresses, &public_address?/1),
      do: :ok,
      else: {:error, "host must resolve only to public addresses"}
  end

  defp ipv4_mapped(a, b), do: {a >>> 8, a &&& 0xFF, b >>> 8, b &&& 0xFF}

  defp normalize_url_host(uri, host), do: %{uri | host: host} |> URI.to_string()
end
