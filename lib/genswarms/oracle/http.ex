defmodule Genswarms.Oracle.Http do
  @moduledoc """
  Minimal HTTPS client over `curl` (like genswarms-evm's RPC transport). Secrets never
  reach `argv`: headers go through a `-K` config file written `0600` and deleted after
  the call. No redirects are followed (`--max-redirs 0`), so a gated URL cannot bounce
  to a private address; `resolve:` pins the address the URL gate checked.

  `request(method, url, opts)` → `{:ok, %{status: int, body: binary}}` | `{:error, reason}`.
  Options: `headers: [{name, value}]`, `body: binary`, `timeout_s:` (30),
  `max_bytes:` (5 MB), `resolve: {host, ip_tuple}`, `https_only:` (true).
  """

  alias Genswarms.Oracle.UrlGate

  def request(method, url, opts \\ []) when method in [:get, :post, :put] do
    dir = System.tmp_dir!()
    tag = "gso-#{System.unique_integer([:positive])}"
    cfg = Path.join(dir, tag <> ".cfg")
    out = Path.join(dir, tag <> ".out")
    body_file = Path.join(dir, tag <> ".body")

    try do
      header_lines =
        opts
        |> Keyword.get(:headers, [])
        |> Enum.map_join("", fn {k, v} -> ~s(header = "#{escape(k)}: #{escape(v)}"\n) end)

      File.write!(cfg, header_lines)
      File.chmod!(cfg, 0o600)

      args =
        [
          "-sS",
          "-X",
          method |> Atom.to_string() |> String.upcase(),
          "--max-time",
          to_string(Keyword.get(opts, :timeout_s, 30)),
          "--max-filesize",
          to_string(Keyword.get(opts, :max_bytes, 5_000_000)),
          "--max-redirs",
          "0",
          "-K",
          cfg,
          "-o",
          out,
          "-w",
          "%{http_code}"
        ] ++
          if(Keyword.get(opts, :https_only, true), do: ["--proto", "=https"], else: []) ++
          resolve_args(url, Keyword.get(opts, :resolve)) ++
          body_args(Keyword.get(opts, :body), body_file) ++ ["--", url]

      case System.cmd(curl(), args, stderr_to_stdout: true) do
        {code, 0} ->
          {:ok, %{status: parse_code(code), body: File.read!(out)}}

        {_msg, exit} ->
          {:error, {:transport, curl_error(exit)}}
      end
    rescue
      e -> {:error, {:transport, Exception.message(e)}}
    after
      Enum.each([cfg, out, body_file], &File.rm/1)
    end
  end

  defp resolve_args(_url, nil), do: []

  defp resolve_args(url, {host, address}) do
    port = URI.parse(url).port || 443
    ["--resolve", "#{host}:#{port}:#{UrlGate.format_resolve_address(address)}"]
  end

  defp body_args(nil, _file), do: []

  defp body_args(body, file) do
    File.write!(file, body)
    ["--data-binary", "@" <> file]
  end

  defp parse_code(code) do
    case Integer.parse(String.trim(code) |> String.slice(-3, 3)) do
      {n, _} -> n
      :error -> 0
    end
  end

  # curl exit codes: no URL or key material in the reason.
  defp curl_error(6), do: :dns
  defp curl_error(7), do: :connect
  defp curl_error(28), do: :timeout
  defp curl_error(35), do: :tls
  defp curl_error(63), do: :too_large
  defp curl_error(n), do: {:curl_exit, n}

  defp escape(v),
    do:
      v
      |> to_string()
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace(~r/[\r\n]/, "")

  defp curl, do: System.find_executable("curl") || "/usr/bin/curl"
end
