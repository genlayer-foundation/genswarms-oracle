defmodule Genswarms.Oracle.Strategy.NextEvent do
  @moduledoc """
  "The next qualifying item after the anchor, before the deadline" (kind
  `tweet_proxy`; X posts via an `EvidenceReader`).

  1. Before the oracle goes ready the shard anchors it: the reader's newest original
     item becomes `set_anchor(url)`.
  2. While waiting, it asks the reader for the first original item after the anchor.
     Found and published before the deadline: its text is registered with the evidence
     proxy, then the oracle is resolved with the item's permalink.
  3. No item by the deadline: the oracle is resolved with the spec's
     `no_event_sentinel`, which the contract maps to `no_event_outcome` on chain.
  4. The reader keeps failing past the deadline: a grace period (`grace_sec`, default
     6 h), then an off-chain refund.

  There is no evidence window: an UNDETERMINED verdict is a refund.
  """
  @behaviour Genswarms.Oracle.Strategy

  alias Genswarms.Oracle.{EvidenceProxy, EvidenceReader, Strategy}

  @impl true
  def needs_anchor?(_job), do: true

  @impl true
  def on_undetermined(_job, _ctx, _now_ms), do: {:refund, "oracle undetermined"}

  @doc "The anchor: the newest original item of the target account."
  def find_anchor(job, ctx) do
    with {:ok, reader} <- reader(job, ctx),
         {:ok, items} <- EvidenceReader.call(reader, :find, [%{"handle" => handle(job, ctx)}]) do
      case EvidenceReader.latest_original(items) do
        nil -> {:error, :no_original_posts}
        item -> {:ok, Map.take(item, ["id", "url", "published_at", "author"])}
      end
    end
  end

  @impl true
  def waiting_resolution(job, ctx, now_ms) do
    anchor_id = get_in(job.anchor || %{}, ["id"])

    result =
      with {:ok, reader} <- reader(job, ctx),
           {:ok, items} <-
             EvidenceReader.call(reader, :find, [
               %{"handle" => handle(job, ctx), "after_id" => anchor_id}
             ]) do
        case EvidenceReader.next_original_after(items, anchor_id) do
          nil -> :none
          item -> {:found, item}
        end
      end

    case result do
      {:found, item} ->
        case qualified(item, job, ctx) do
          :ok -> register(item, job, ctx, now_ms)
          :late -> no_event(job, ctx, now_ms)
          {:error, reason} -> grace_or_refund(job, ctx, now_ms, reason)
        end

      :none ->
        no_event(job, ctx, now_ms)

      {:error, reason} ->
        grace_or_refund(job, ctx, now_ms, reason)
    end
  end

  defp register(item, job, ctx, now_ms) do
    case EvidenceProxy.register(ctx.evidence_proxy || %{}, item["url"], item["text"] || "") do
      {:ok, proxy} ->
        {:evidence_ready, item["url"],
         %{
           "kind" => "next_event",
           "item" => Map.take(item, ["id", "url", "published_at", "author"]),
           "proxy" => proxy
         }}

      {:error, :conflict} ->
        # The proxy already holds a different snapshot of this URL. Validators read
        # what is stored, so resolve anyway: first write wins by design.
        {:evidence_ready, item["url"],
         %{
           "kind" => "next_event",
           "item" => Map.take(item, ["id", "url"]),
           "proxy" => %{"conflict" => true}
         }}

      {_, reason} ->
        grace_or_refund(job, ctx, now_ms, {:evidence_proxy, reason})
    end
  end

  defp no_event(job, ctx, now_ms) do
    if Strategy.deadline_passed?(ctx.spec_mod, job.spec, now_ms) do
      case sentinel(job, ctx) do
        s when is_binary(s) and s != "" ->
          {:evidence_ready, s, %{"kind" => "next_event", "no_event" => true}}

        _ ->
          {:refund, "deadline passed with no qualifying item and no sentinel",
           %{"no_event" => true}}
      end
    else
      {:schedule, now_ms + ctx.poll_interval_ms}
    end
  end

  defp grace_or_refund(job, ctx, now_ms, reason) do
    cond do
      not Strategy.deadline_passed?(ctx.spec_mod, job.spec, now_ms) ->
        {:error, reason}

      is_nil(job.grace_started_at) and ctx.grace_sec <= 0 ->
        {:refund, "source unavailable past grace: #{inspect(reason)}",
         %{"error" => inspect(reason)}}

      is_nil(job.grace_started_at) ->
        {:start_grace, reason}

      now_ms - job.grace_started_at >= ctx.grace_sec * 1000 ->
        {:refund, "source unavailable past grace: #{inspect(reason)}",
         %{"error" => inspect(reason)}}

      true ->
        {:error, reason}
    end
  end

  # An item published after the deadline does not count (the contract also checks this
  # from the post id; here it decides between resolving and the no-event path).
  defp qualified(item, job, ctx) do
    with {:ok, deadline_ms} <- Strategy.deadline_ms(ctx.spec_mod, job.spec),
         {:ok, published_ms} <- published_ms(item["published_at"]) do
      if published_ms <= deadline_ms, do: :ok, else: :late
    end
  end

  @twitter ~r/^\w{3} (\w{3}) (\d{1,2}) (\d{2}):(\d{2}):(\d{2}) ([+-]\d{4}) (\d{4})$/
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @doc false
  def published_ms(s) when is_binary(s) do
    s = String.trim(s)

    case DateTime.from_iso8601(s) do
      {:ok, dt, _} ->
        {:ok, DateTime.to_unix(dt, :millisecond)}

      _ ->
        with [_, mon, d, h, mi, sec, off, y] <- Regex.run(@twitter, s),
             m when is_integer(m) <- Enum.find_index(@months, &(&1 == mon)),
             {:ok, date} <- Date.new(String.to_integer(y), m + 1, String.to_integer(d)),
             {:ok, time} <-
               Time.new(String.to_integer(h), String.to_integer(mi), String.to_integer(sec)),
             {:ok, naive} <- NaiveDateTime.new(date, time),
             {:ok, off_s} <- offset(off) do
          {:ok,
           naive
           |> DateTime.from_naive!("Etc/UTC")
           |> DateTime.add(-off_s, :second)
           |> DateTime.to_unix(:millisecond)}
        else
          _ -> {:error, {:bad_published_at, s}}
        end
    end
  end

  def published_ms(_), do: {:error, :missing_published_at}

  defp offset(<<sign, hh::binary-size(2), mm::binary-size(2)>>) when sign in [?+, ?-] do
    with {h, ""} when h <= 23 <- Integer.parse(hh), {m, ""} when m <= 59 <- Integer.parse(mm) do
      sec = h * 3600 + m * 60
      {:ok, if(sign == ?-, do: -sec, else: sec)}
    else
      _ -> :error
    end
  end

  defp offset(_), do: :error

  defp reader(job, ctx) do
    case Map.get(ctx.readers || %{}, job.spec["kind"]) do
      nil -> {:error, {:no_reader_for_kind, job.spec["kind"]}}
      r -> {:ok, r}
    end
  end

  defp handle(job, ctx), do: ctx.spec_mod.target_handle(job.spec)

  defp sentinel(job, ctx) do
    if function_exported?(ctx.spec_mod, :no_event_sentinel, 1),
      do: ctx.spec_mod.no_event_sentinel(job.spec)
  end
end
