defmodule Genswarms.Oracle.EvidenceReader.Sorsa do
  @moduledoc """
  X (Twitter) timeline reader over the Sorsa API (`POST {base}/v3/user-tweets`,
  header `ApiKey`). Env (read by the host): `SORSA_API_KEY`, `SORSA_BASE_URL`
  (default `https://api.sorsa.io`).

  Options: `api_key:` (required), `base_url:`, `max_pages:` (5), `http:`
  (`fn method, url, opts -> {:ok, %{status, body}} end`, default `Genswarms.Oracle.Http.request/3`).

  HTTP 429 / 5xx and a window that does not reach `after_id` are
  `{:error, {:unavailable, _}}` (retryable); other 4xx are `{:error, {:http, status}}`.
  """

  @behaviour Genswarms.Oracle.EvidenceReader

  alias Genswarms.Oracle.{EvidenceReader, Http}

  @default_base "https://api.sorsa.io"

  @impl true
  def find(%{"handle" => handle} = q, opts) do
    key = Keyword.get(opts, :api_key)

    if key in [nil, ""] do
      {:error, :sorsa_api_key_missing}
    else
      clean = String.trim_leading(handle, "@")
      until = q["after_id"] && EvidenceReader.id_key(q["after_id"])
      pages(clean, until, nil, Keyword.get(opts, :max_pages, 5), [], key, opts)
    end
  end

  def find(_q, _opts), do: {:error, :handle_required}

  defp pages(_h, until, _cursor, 0, acc, _key, _opts) do
    if is_nil(until), do: {:ok, acc}, else: {:error, {:unavailable, :window_truncated}}
  end

  defp pages(handle, until, cursor, left, acc, key, opts) do
    base =
      opts |> Keyword.get(:base_url, @default_base) |> to_string() |> String.trim_trailing("/")

    http = Keyword.get(opts, :http, &Http.request/3)

    payload =
      %{"username" => handle}
      |> then(&if(cursor, do: Map.put(&1, "next_cursor", cursor), else: &1))

    case http.(:post, base <> "/v3/user-tweets",
           headers: [{"ApiKey", key}, {"Content-Type", "application/json"}],
           body: Jason.encode!(payload)
         ) do
      {:ok, %{status: s}} when s in [429, 500, 502, 503, 504] ->
        {:error, {:unavailable, {:http, s}}}

      {:ok, %{status: s}} when s >= 400 ->
        {:error, {:http, s}}

      {:ok, %{status: 200, body: body}} ->
        with {:ok, decoded} <- Jason.decode(body),
             list when is_list(list) <- tweet_list(decoded) do
          page = for item <- list, is_map(item), do: normalize(handle, item)
          acc = acc ++ page
          next = is_map(decoded) && (decoded["next_cursor"] || decoded["nextCursor"])

          cond do
            until && Enum.any?(page, &(EvidenceReader.id_key(&1["id"]) <= until)) -> {:ok, acc}
            is_binary(next) and next != "" -> pages(handle, until, next, left - 1, acc, key, opts)
            is_nil(until) -> {:ok, acc}
            true -> {:error, {:unavailable, :window_truncated}}
          end
        else
          _ -> {:error, :bad_response}
        end

      {:ok, %{status: s}} ->
        {:error, {:http, s}}

      {:error, reason} ->
        {:error, {:unavailable, reason}}
    end
  end

  defp tweet_list(%{"tweets" => l}) when is_list(l), do: l
  defp tweet_list(%{"data" => l}) when is_list(l), do: l
  defp tweet_list(l) when is_list(l), do: l
  defp tweet_list(_), do: nil

  @doc false
  def normalize(handle, item) do
    id = to_string(item["id"] || item["tweet_id"] || item["rest_id"] || "")

    %{
      "id" => id,
      "url" => item["url"] || item["tweet_url"] || "https://x.com/#{handle}/status/#{id}",
      "text" => item["text"] || item["full_text"] || item["content"] || "",
      "published_at" => item["created_at"] || item["createdAt"] || item["date"],
      "author" => handle,
      "original" =>
        not truthy(item["in_reply_to_status_id"] || item["is_reply"]) and
          not truthy(item["retweeted_status"] || item["is_retweet"] || item["is_repost"])
    }
  end

  defp truthy(v), do: v not in [nil, false, "", 0]
end
