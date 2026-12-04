defmodule Genswarms.Oracle.SourceCheck do
  @moduledoc """
  Source preflight (A8, A14, A15): "can these sources settle this claim?", answered by
  the shared, permissionless SourceCheck contract on GenLayer
  (`check(url, claim)`, `get_verdict(url, claim)`, `get_check_count()`).

  **Claim-aware by default.** Every source is judged against the oracle's claim (title,
  description and rules, ≤ 2000 code points). A domain source is checked at its homepage
  (the deep page usually does not exist yet); for a domain, `usable` and
  `readable_irrelevant` both mean "validators can read it". A URL source must be
  `usable`.

  **Advisory.** A verdict informs intake; it never blocks creation or resolution.

  Per source: URL gate and deny-list → verdict cache (`Store.source_verdict`, key
  `"<url|domain>:<canonical url>:<sha256(claim)>"`, TTL `ttl_s`, default 7 days) → the
  contract's newest verdict for the pair, if fresh → otherwise a new `check` transaction,
  polled with back-off (15 s → 60 s, 300 s budget) until decided. A check that outruns
  the budget is cached as `pending` with its tx id, and the next request within
  `resume_window_s` keeps polling that transaction instead of paying for another.

  ## As an object

      {"action": "check_sources", "request_id": "r1", "spec": {…neutral spec…}}
      {"action": "check_sources", "request_id": "r1", "claim": "…",
       "sources": [{"domain": "example.org"}, {"url": "https://example.org/results"}]}
      {"action": "cache_status", "spec": {…}}            → synchronous reply

  Only `requesters` may ask. The result is delivered to the requester as
  `{"action": "source_check_result", "request_id", "confidence", "advisory": true,
  "results": [...]}`.

  ## As a library

  `verify/2` (blocking, may write) and `cached/2` (cache only) take the same request map.
  """

  # genswarms object (ObjectHandler callbacks by convention; genswarms is a peer dep).

  alias Genswarms.Oracle.{Deliver, IntelligentOracle, SourceBlocklist, Spec, UrlGate}

  @statuses ~w(usable readable_irrelevant paywall login consent bot_check empty error)
  @default_ttl_s 7 * 24 * 60 * 60
  @resume_window_s 3 * 60 * 60

  def statuses, do: @statuses

  # ── canonicalisation (mirrors contracts/source_check.py) ──────────────────────

  @doc "Contract `canonical_url`: trim, drop `#fragment`, lower-case scheme and authority."
  def canonical_url(url) do
    target = url |> to_string() |> String.trim()
    target = target |> String.split("#", parts: 2) |> hd()

    case :binary.match(target, "://") do
      :nomatch ->
        target

      {at, 3} ->
        prefix = target |> binary_part(0, at + 3) |> String.downcase()
        rest = binary_part(target, at + 3, byte_size(target) - at - 3)

        case :binary.match(rest, ["/", "?"]) do
          :nomatch ->
            prefix <> String.downcase(rest)

          {end_at, _} ->
            prefix <>
              String.downcase(binary_part(rest, 0, end_at)) <>
              binary_part(rest, end_at, byte_size(rest) - end_at)
        end
    end
  end

  @doc "Contract `canonical_claim`: collapse whitespace runs, nothing else."
  def normalize_claim(claim), do: claim |> to_string() |> String.split() |> Enum.join(" ")

  def claim_fingerprint(""), do: "noclaim"

  def claim_fingerprint(claim),
    do: :crypto.hash(:sha256, normalize_claim(claim)) |> Base.encode16(case: :lower)

  # ── object ───────────────────────────────────────────────────────────────────

  def init(config) do
    config = Map.new(config)

    if Map.get(config, :mode, :dev) == :prod and
         Map.fetch!(config, :client_mod).mode(config[:client_ctx]) == :mock do
      {:error, :mock_client_refused_in_prod}
    else
      {:ok,
       %{
         opts: opts_from(config),
         name: Map.get(config, :name, :oracle_source_check),
         requesters: Enum.map(Map.get(config, :requesters, []), &to_string/1),
         deliver_fn:
           Map.get(config, :deliver_fn) || Deliver.default(Map.get(config, :swarm_name)),
         running: %{}
       }}
    end
  end

  def interface do
    %{
      "check_sources" => %{
        input: ~s({"action":"check_sources","request_id":"r1","spec":{…}}),
        output: "source_check_result (async)"
      },
      "cache_status" => %{
        input: ~s({"action":"cache_status","spec":{…}}),
        output: "cached verdicts (sync)"
      }
    }
  end

  def handle_message(from, content, state) do
    allowed? = to_string(from) in state.requesters

    case Jason.decode(content) do
      {:ok, %{"action" => "check_sources"} = msg} when allowed? ->
        key = msg["request_id"] || Integer.to_string(System.unique_integer([:positive]))

        if Map.has_key?(state.running, key) do
          {:noreply, state}
        else
          me = self()
          opts = state.opts

          {:ok, pid} =
            Task.start(fn ->
              result = safe_verify(msg, opts)
              send(me, {:source_check_done, key, from, result})
            end)

          Process.monitor(pid)
          {:noreply, put_in(state.running[key], %{pid: pid, from: from})}
        end

      {:ok, %{"action" => "cache_status"} = msg} when allowed? ->
        {:reply, Jason.encode!(Map.put(cached(msg, state.opts), "action", "source_check_cache")),
         state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:source_check_done, key, from, result}, state) do
    if Map.has_key?(state.running, key) do
      state.deliver_fn.(
        from,
        state.name,
        Jason.encode!(
          result
          |> Map.put("action", "source_check_result")
          |> Map.put("request_id", key)
        )
      )
    end

    {:noreply, %{state | running: Map.delete(state.running, key)}}
  end

  def handle_info({:DOWN, _ref, :process, pid, reason}, state) do
    case Enum.find(state.running, fn {_k, r} -> r.pid == pid end) do
      {key, run} when reason != :normal ->
        state.deliver_fn.(
          run.from,
          state.name,
          Jason.encode!(%{
            action: "source_check_result",
            request_id: key,
            confidence: "verification_incomplete",
            advisory: true,
            results: [],
            error: "verification stopped before it finished"
          })
        )

        {:noreply, %{state | running: Map.delete(state.running, key)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── library ──────────────────────────────────────────────────────────────────

  @doc """
  Options (also the object's config keys): `client_mod`, `client_ctx`, `contract`,
  `store_mod`, `spec_mod` (default `Spec.Neutral`), `ttl_s`, `resume_window_s`,
  `blocklist` / `source_blocklist` / `source_blocklist_path`, `resolver`, `now_s`
  (fn), `sleep_fn`, `poll_interval_ms` (15_000), `poll_interval_cap_ms` (60_000),
  `poll_budget_ms` (300_000).
  """
  def opts_from(config) do
    config = Map.new(config)

    %{
      client_mod: Map.fetch!(config, :client_mod),
      client_ctx: Map.get(config, :client_ctx),
      contract: Map.get(config, :contract),
      store_mod: Map.get(config, :store_mod),
      spec_mod: Map.get(config, :spec_mod, Spec.Neutral),
      ttl_s: Map.get(config, :ttl_s, @default_ttl_s),
      resume_window_s: Map.get(config, :resume_window_s, @resume_window_s),
      blocklist: Map.get(config, :blocklist) || SourceBlocklist.from_config!(config),
      resolver: Map.get(config, :resolver, &UrlGate.resolve_host/1),
      now_s: Map.get(config, :now_s, fn -> System.os_time(:second) end),
      sleep_fn: Map.get(config, :sleep_fn, &Process.sleep/1),
      poll_interval_ms: Map.get(config, :poll_interval_ms, 15_000),
      poll_interval_cap_ms: Map.get(config, :poll_interval_cap_ms, 60_000),
      poll_budget_ms: Map.get(config, :poll_budget_ms, 300_000)
    }
  end

  defp safe_verify(msg, opts) do
    verify(msg, opts)
  rescue
    e ->
      %{
        "confidence" => "verification_incomplete",
        "advisory" => true,
        "results" => [],
        "error" => Exception.message(e)
      }
  end

  @doc "Check every source of a request. Blocking (minutes when a check runs)."
  def verify(req, opts) do
    opts = if is_map(opts) and Map.has_key?(opts, :client_mod), do: opts, else: opts_from(opts)

    case request(req, opts) do
      {:ok, claim, sources} ->
        results = Enum.map(sources, &check_one(&1, claim, opts))
        summary(claim, results)

      {:error, reason} ->
        %{
          "confidence" => "verification_incomplete",
          "advisory" => true,
          "results" => [],
          "error" => reason
        }
    end
  end

  @doc "Cached verdicts only (no chain calls)."
  def cached(req, opts) do
    opts = if is_map(opts) and Map.has_key?(opts, :client_mod), do: opts, else: opts_from(opts)

    case request(req, opts) do
      {:ok, claim, sources} ->
        results =
          Enum.map(sources, fn src ->
            case prepare(src, claim, opts) do
              {:ok, p} -> (cache_get(p, opts) || base_row(p, "unchecked")) |> Map.delete("tx_id")
              {:result, row} -> row
            end
          end)

        summary(claim, results)

      {:error, reason} ->
        %{
          "confidence" => "verification_incomplete",
          "advisory" => true,
          "results" => [],
          "error" => reason
        }
    end
  end

  defp request(%{"spec" => spec}, opts) when is_map(spec) do
    case opts.spec_mod.normalize(Map.put_new(spec, "id", "preflight"), []) do
      {:ok, s} ->
        {:ok, opts.spec_mod.claim(s), opts.spec_mod.sources(s)}

      {:error, errors} ->
        {:error,
         "invalid spec: " <> Enum.map_join(errors, "; ", &"#{&1["field"]} #{&1["message"]}")}
    end
  end

  defp request(%{"sources" => sources, "claim" => claim}, _opts)
       when is_list(sources) and is_binary(claim) do
    srcs =
      Enum.flat_map(sources, fn
        %{"domain" => d} when is_binary(d) -> [{:domain, d}]
        %{"url" => u} when is_binary(u) -> [{:url, u}]
        _ -> []
      end)

    if srcs == [] or String.trim(claim) == "",
      do: {:error, "sources and claim are required"},
      else: {:ok, String.slice(claim, 0, 2_000), srcs}
  end

  defp request(_req, _opts), do: {:error, "request needs a spec, or sources and a claim"}

  defp prepare({:domain, raw}, claim, opts) do
    domain = IntelligentOracle.normalize_domain(raw)

    cond do
      SourceBlocklist.normalize_domain(domain) == "" ->
        {:result,
         %{"source" => raw, "type" => "domain", "status" => "invalid", "advisory_ok" => false}}

      not SourceBlocklist.allowed?(opts.blocklist, domain) ->
        {:result,
         %{"source" => domain, "type" => "domain", "status" => "blocked", "advisory_ok" => false}}

      true ->
        url = "https://#{domain}/"

        {:ok,
         %{
           type: "domain",
           source: domain,
           url: url,
           key: "domain:#{canonical_url(url)}:#{claim_fingerprint(claim)}",
           claim: claim
         }}
    end
  end

  defp prepare({:url, raw}, claim, opts) do
    case UrlGate.gate_url(raw, opts.resolver, blocklist: opts.blocklist) do
      {:ok, %{url: url}} ->
        {:ok,
         %{
           type: "url",
           source: raw,
           url: url,
           key: "url:#{canonical_url(url)}:#{claim_fingerprint(claim)}",
           claim: claim
         }}

      {:error, reason} ->
        {:result,
         %{
           "source" => raw,
           "type" => "url",
           "status" => "error",
           "error" => reason,
           "advisory_ok" => false
         }}
    end
  end

  defp check_one(src, claim, opts) do
    case prepare(src, claim, opts) do
      {:result, row} -> row
      {:ok, p} -> resolve_source(p, opts)
    end
  end

  defp resolve_source(p, opts) do
    now = opts.now_s.()

    case cache_get(p, opts) do
      %{"status" => "pending", "tx_id" => tx, "pending_since" => since}
      when is_binary(tx) and is_integer(since) ->
        if now - since <= opts.resume_window_s,
          do: poll(p, tx, since, nil, opts),
          else: fresh(p, opts)

      %{"status" => s} = row when s in @statuses ->
        Map.put(row, "cached", true)

      _ ->
        fresh(p, opts)
    end
  end

  # The contract may already hold a fresh verdict for this exact pair (anyone can call
  # check): read it before paying for a new one.
  defp fresh(p, opts) do
    now = opts.now_s.()

    case read_verdict(p, opts) do
      {:ok, %{"found" => true, "checked_at" => at} = v} when is_binary(at) ->
        case Genswarms.Oracle.Time.unix(at) do
          {:ok, t} when now - t <= opts.ttl_s ->
            row = verdict_row(p, v)
            cache_put(p, row, opts)
            row

          _ ->
            submit(p, opts)
        end

      _ ->
        submit(p, opts)
    end
  end

  defp submit(p, opts) do
    now = opts.now_s.()
    before = read_count(opts)
    bucket = div(now, max(opts.ttl_s, 1))

    key =
      "source_check:" <>
        (:crypto.hash(:sha256, p.key) |> Base.encode16(case: :lower) |> binary_part(0, 32)) <>
        ":#{bucket}"

    case opts.client_mod.write(opts.client_ctx, key, opts.contract, "check", [p.url, p.claim], []) do
      {:ok, %{tx_id: tx}} ->
        cache_put(
          p,
          base_row(p, "pending") |> Map.merge(%{"tx_id" => tx, "pending_since" => now}),
          opts
        )

        poll(p, tx, now, before, opts)

      {:error, reason} ->
        base_row(p, "error")
        |> Map.put("error", "check could not be submitted: #{inspect(reason)}")
        |> Map.put("retryable", true)
    end
  end

  defp poll(p, tx, since, before, opts) do
    deadline = System.monotonic_time(:millisecond) + opts.poll_budget_ms
    do_poll(p, tx, since, before, opts.poll_interval_ms, deadline, opts)
  end

  defp do_poll(p, tx, since, before, interval, deadline, opts) do
    case opts.client_mod.tx_status(opts.client_ctx, tx) do
      {:ok, %{decided: true, successful: true}} ->
        case read_verdict(p, opts) do
          {:ok, %{"found" => true, "index" => idx} = v} when is_nil(before) or idx >= before ->
            row = verdict_row(p, v) |> Map.put("tx_id", tx)
            cache_put(p, row, opts)
            row

          _ ->
            retry_or_pending(p, tx, since, before, interval, deadline, opts)
        end

      {:ok, %{decided: true, successful: false}} ->
        # [TRANSIENT] / [LLM_ERROR]: nothing was recorded. Retry later; never cached as
        # a verdict about the page.
        base_row(p, "error")
        |> Map.merge(%{
          "tx_id" => tx,
          "error" => "check transaction failed; retry later",
          "retryable" => true
        })

      _ ->
        retry_or_pending(p, tx, since, before, interval, deadline, opts)
    end
  end

  defp retry_or_pending(p, tx, since, before, interval, deadline, opts) do
    if System.monotonic_time(:millisecond) + interval > deadline do
      base_row(p, "pending")
      |> Map.merge(%{"tx_id" => tx, "pending_since" => since, "retryable" => true})
    else
      opts.sleep_fn.(interval)
      do_poll(p, tx, since, before, min(interval * 2, opts.poll_interval_cap_ms), deadline, opts)
    end
  end

  defp read_verdict(p, opts) do
    if opts.contract in [nil, ""],
      do: {:error, :source_check_contract_not_configured},
      else: opts.client_mod.read(opts.client_ctx, opts.contract, "get_verdict", [p.url, p.claim])
  end

  defp read_count(opts) do
    case opts.client_mod.read(opts.client_ctx, opts.contract, "get_check_count", []) do
      {:ok, n} when is_integer(n) -> n
      _ -> nil
    end
  end

  defp verdict_row(p, v) do
    status = if v["status"] in @statuses, do: v["status"], else: "error"

    base_row(p, status)
    |> Map.merge(%{"why" => v["why"], "checked_at" => v["checked_at"], "index" => v["index"]})
  end

  defp base_row(p, status) do
    %{
      "source" => p.source,
      "type" => p.type,
      "url" => p.url,
      "status" => status,
      "advisory_ok" => ok?(p.type, status)
    }
  end

  defp ok?("domain", s), do: s in ["usable", "readable_irrelevant"]
  defp ok?("url", s), do: s == "usable"
  defp ok?(_, _), do: false

  defp cache_get(p, opts) do
    if opts.store_mod,
      do: opts.store_mod.source_verdict(p.key, opts.ttl_s, opts.now_s.()),
      else: nil
  end

  defp cache_put(p, row, opts) do
    if opts.store_mod,
      do: opts.store_mod.save_source_verdict(p.key, Map.delete(row, "cached"), opts.now_s.()),
      else: :ok
  end

  defp summary(claim, results) do
    confidence =
      cond do
        Enum.any?(
          results,
          &(&1["status"] in ["blocked", "invalid"] or
                (&1["status"] in @statuses and &1["status"] != "error" and
                   &1["advisory_ok"] == false))
        ) ->
          "sources_may_not_work"

        results != [] and Enum.all?(results, &(&1["advisory_ok"] == true)) ->
          "sources_look_good"

        true ->
          "verification_incomplete"
      end

    %{
      "confidence" => confidence,
      "advisory" => true,
      "claim_fingerprint" => claim_fingerprint(claim),
      "results" => results
    }
  end
end
