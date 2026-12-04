defmodule Genswarms.Oracle.EvidenceReader do
  @moduledoc """
  Evidence readers (S12): where a strategy looks for the item that settles an oracle.
  Providers are modules under `EvidenceReader.*`, chosen per oracle kind in config:

      readers: %{"tweet_proxy" => {Genswarms.Oracle.EvidenceReader.Sorsa, api_key: …}}

  An item is `%{"id", "url", "published_at", "author", "text", "original"}`
  (`original`: not a reply or repost; quotes count).

  `find/2` query: `%{"handle" => h}` returns the newest-first timeline; with
  `"after_id" => id` the result **must provably reach back** to that id, or the reader
  returns `{:error, {:unavailable, :window_truncated}}` instead of a silently truncated
  list (a truncated window could make a later post look like the first one after the
  anchor).
  """

  @type item :: map()

  @callback find(query :: map(), opts :: keyword()) ::
              {:ok, [item()]} | {:error, {:unavailable, term()}} | {:error, term()}
  @callback fetch(url :: String.t(), opts :: keyword()) :: {:ok, item()} | {:error, term()}

  @optional_callbacks fetch: 2

  @doc "Newest original item."
  def latest_original(items) do
    items
    |> Enum.filter(&(&1["original"] != false))
    |> Enum.max_by(&sort_key/1, fn -> nil end)
  end

  @doc "First original item strictly after `anchor_id` (by numeric id)."
  def next_original_after(items, anchor_id) do
    anchor = id_key(anchor_id)

    items
    |> Enum.filter(&(&1["original"] != false and id_key(&1["id"]) > anchor))
    |> Enum.min_by(&id_key(&1["id"]), fn -> nil end)
  end

  def id_key(v) do
    case Integer.parse(to_string(v || "")) do
      {n, ""} -> n
      _ -> 0
    end
  end

  defp sort_key(i), do: {i["published_at"] || "", id_key(i["id"])}

  @doc "Call a configured reader (`module` or `{module, opts}`)."
  def call({mod, opts}, fun, args), do: apply(mod, fun, args ++ [opts])
  def call(mod, fun, args) when is_atom(mod), do: apply(mod, fun, args ++ [[]])
end
