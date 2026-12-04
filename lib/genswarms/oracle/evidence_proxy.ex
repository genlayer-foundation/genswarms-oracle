defmodule Genswarms.Oracle.EvidenceProxy do
  @moduledoc """
  Client for an evidence proxy: an immutable public snapshot store validators read
  (S13; the runner app ships the server). The keeper registers the settling item's text
  under its source URL before resolving; the oracle (kind `tweet_proxy`) then fetches
  `{proxy}/by-url?url=<encoded source url>`.

  `PUT {proxy}/e/{key}` with `{"source_url", "text"}` and `Authorization: Bearer
  <write token>`. 200/201 = stored (or the same bytes already were); 409 = a different
  body is already stored under that URL (first write wins).

  Config: `%{url: base, write_token: token}` (env `EVIDENCE_PROXY_URL`,
  `EVIDENCE_PROXY_WRITE_TOKEN`), optional `http:`.
  """

  alias Genswarms.Oracle.Http

  @doc "Snapshot key for a source URL (X posts by status id, other URLs by hash)."
  def key_for(url) do
    case Genswarms.Oracle.IntelligentOracle.parse_post_url(url) do
      {:ok, {_handle, id}} ->
        "x-" <> id

      :error ->
        "u-" <>
          (:crypto.hash(:sha256, canonical(url))
           |> Base.encode16(case: :lower)
           |> binary_part(0, 32))
    end
  end

  def canonical(url), do: Genswarms.Oracle.SourceCheck.canonical_url(url)

  def register(%{url: base, write_token: token} = cfg, source_url, text)
      when is_binary(base) and base != "" and is_binary(token) and token != "" do
    http = Map.get(cfg, :http, &Http.request/3)
    url = String.trim_trailing(base, "/") <> "/e/" <> key_for(source_url)

    case http.(:put, url,
           headers: [{"Authorization", "Bearer " <> token}, {"Content-Type", "application/json"}],
           body: Jason.encode!(%{source_url: source_url, text: text}),
           https_only: Map.get(cfg, :https_only, true)
         ) do
      {:ok, %{status: s}} when s in [200, 201] ->
        {:ok, %{"proxy_url" => url, "key" => key_for(source_url)}}

      {:ok, %{status: 409}} ->
        {:error, :conflict}

      {:ok, %{status: s}} when s in [429, 500, 502, 503, 504] ->
        {:transport_error, {:http, s}}

      {:ok, %{status: s}} ->
        {:error, {:http, s}}

      {:error, reason} ->
        {:transport_error, reason}
    end
  end

  def register(_cfg, _url, _text), do: {:error, :evidence_proxy_not_configured}
end
