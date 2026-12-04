defmodule Genswarms.Oracle.Client.Mock do
  @moduledoc """
  In-memory GenLayer for development and tests: a factory, the IO v2 `web` and
  `tweet_proxy` oracle kinds and a SourceCheck contract, modelled closely enough to drive
  the keeper through a full lifecycle (CONTRACT_API.md semantics: attempt keys, statuses,
  void, sentinel, anchors, owner gating).

  **Never use it in production.** `mode/1` is `:mock`, and every object started with
  `mode: :prod` refuses it.

      {:ok, mock} = Client.Mock.start_link(factory: "0xFAC…", source_check: "0x5C…")
      Client.Mock.push_verdict(mock, "m-1", "UNDETERMINED")
      Client.Mock.push_verdict(mock, "m-1", "Yes")

  Verdicts: a queue per market id (`push_verdict/3`), then the global queue
  (`push_verdict/2`), then `default_verdict` (`"UNDETERMINED"`). A verdict is an outcome
  string, or `{:revert, "[TRANSIENT] …"}` to make the attempt revert. SourceCheck
  verdicts: `source_verdict_fn` (`fn url, claim -> "usable" end`).

  Options: `factory:`, `source_check:`, `address:` (the sender), `now_fn:` (unix
  seconds), `finalize_after:` (status polls before a tx reports FINALIZED, default 0),
  `name:`.
  """

  @behaviour Genswarms.Oracle.Client

  use GenServer

  alias Genswarms.Oracle.{IntelligentOracle, SourceCheck}

  @default_address "0x00000000000000000000000000000000000000a1"

  # ── API ──────────────────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def push_verdict(mock, verdict), do: GenServer.call(mock, {:push, :global, verdict})

  def push_verdict(mock, market_id, verdict),
    do: GenServer.call(mock, {:push, market_id, verdict})

  def set_now(mock, now), do: GenServer.call(mock, {:set_now, now})
  def advance(mock, seconds), do: GenServer.call(mock, {:advance, seconds})
  def txs(mock), do: GenServer.call(mock, :txs)
  def calls(mock), do: GenServer.call(mock, :calls)
  def oracle(mock, address), do: GenServer.call(mock, {:oracle, address})
  def fail_next_write(mock, reason), do: GenServer.call(mock, {:fail_next_write, reason})

  @doc "Resolve an oracle as a third party would (`anyone` policy tests)."
  def external_write(mock, from, to, method, args),
    do:
      GenServer.call(
        mock,
        {:write, "external:#{System.unique_integer([:positive])}", from, to, method, args}
      )

  # ── Client behaviour ─────────────────────────────────────────────────────────

  @impl Genswarms.Oracle.Client
  def mode(_ctx), do: :mock

  @impl Genswarms.Oracle.Client
  def address(ctx), do: GenServer.call(ctx, :address)

  @impl Genswarms.Oracle.Client
  def write(ctx, action_key, to, method, args, _opts \\ []),
    do: GenServer.call(ctx, {:write, action_key, nil, to, method, args})

  @impl Genswarms.Oracle.Client
  def tx_status(ctx, tx_id), do: GenServer.call(ctx, {:status, tx_id})

  @impl Genswarms.Oracle.Client
  def read(ctx, to, method, args), do: GenServer.call(ctx, {:read, to, method, args})

  @impl Genswarms.Oracle.Client
  def deploy(ctx, action_key, _code, _args, _opts),
    do: GenServer.call(ctx, {:deploy, action_key})

  @impl Genswarms.Oracle.Client
  def health(_ctx), do: :ok

  # ── server ───────────────────────────────────────────────────────────────────

  @impl GenServer
  def init(opts) do
    factory = norm(Keyword.get(opts, :factory, "0x00000000000000000000000000000000000fac01"))
    sc = norm(Keyword.get(opts, :source_check, "0x00000000000000000000000000000000000005c1"))

    {:ok,
     %{
       address: Keyword.get(opts, :address, @default_address),
       now: nil,
       now_fn: Keyword.get(opts, :now_fn, fn -> System.os_time(:second) end),
       finalize_after: Keyword.get(opts, :finalize_after, 0),
       default_verdict: Keyword.get(opts, :default_verdict, "UNDETERMINED"),
       source_verdict_fn: Keyword.get(opts, :source_verdict_fn, fn _url, _claim -> "usable" end),
       verdicts: %{},
       keys: %{},
       txs: %{},
       calls: [],
       fail_next: nil,
       seq: 0,
       factory: factory,
       source_check: sc,
       contracts: %{
         factory => %{type: :factory, oracles: []},
         sc => %{type: :source_check, checks: []}
       }
     }}
  end

  @impl GenServer
  def handle_call(:address, _from, s), do: {:reply, s.address, s}
  def handle_call(:txs, _from, s), do: {:reply, s.txs, s}
  def handle_call(:calls, _from, s), do: {:reply, Enum.reverse(s.calls), s}
  def handle_call({:set_now, now}, _from, s), do: {:reply, :ok, %{s | now: now}}

  def handle_call({:advance, sec}, _from, s),
    do: {:reply, :ok, %{s | now: now(s) + sec}}

  def handle_call({:oracle, addr}, _from, s), do: {:reply, Map.get(s.contracts, norm(addr)), s}
  def handle_call({:fail_next_write, r}, _from, s), do: {:reply, :ok, %{s | fail_next: r}}

  def handle_call({:push, key, v}, _from, s) do
    key = if key == :global, do: :global, else: to_string(key)
    {:reply, :ok, update_in(s.verdicts, &Map.update(&1, key, [v], fn q -> q ++ [v] end))}
  end

  def handle_call({:write, key, from, to, method, args}, _from, s) do
    cond do
      s.fail_next != nil ->
        {:reply, {:error, s.fail_next}, %{s | fail_next: nil}}

      Map.has_key?(s.keys, key) ->
        {:reply, {:ok, %{tx_id: s.keys[key]}}, s}

      true ->
        sender = from || s.address
        s = %{s | calls: [{method, norm(to), args} | s.calls]}
        {result, s} = apply_write(s, sender, norm(to), method, args)
        {tx_id, s} = new_tx(s, key, result)
        {:reply, {:ok, %{tx_id: tx_id}}, s}
    end
  end

  def handle_call({:deploy, key}, _from, s) do
    {tx_id, s} = new_tx(s, key, :ok)
    {:reply, {:ok, %{tx_id: tx_id, contract_address: address_for(tx_id)}}, s}
  end

  def handle_call({:status, tx_id}, _from, s) do
    case Map.get(s.txs, tx_id) do
      nil ->
        {:reply, {:error, :unknown_tx}, s}

      %{polls_left: n} = tx when n > 0 ->
        {:reply, {:ok, pending_status()}, put_in(s.txs[tx_id], %{tx | polls_left: n - 1})}

      %{result: :ok} ->
        {:reply, {:ok, final_status(true)}, s}

      %{result: {:revert, _}} ->
        {:reply, {:ok, final_status(false)}, s}
    end
  end

  def handle_call({:read, to, method, args}, _from, s) do
    {:reply, do_read(s, norm(to), method, args), s}
  end

  defp new_tx(s, key, result) do
    seq = s.seq + 1
    tx_id = "0x" <> String.pad_leading(Integer.to_string(seq, 16), 64, "0")
    tx = %{key: key, result: result, polls_left: s.finalize_after}
    {tx_id, %{s | seq: seq, keys: Map.put(s.keys, key, tx_id), txs: Map.put(s.txs, tx_id, tx)}}
  end

  defp pending_status,
    do: %{
      status: :proposing,
      decided: false,
      final: false,
      successful: false,
      execution_result: :not_voted
    }

  defp final_status(ok?),
    do: %{
      status: :finalized,
      decided: true,
      final: true,
      successful: ok?,
      execution_result: if(ok?, do: :finished_with_return, else: :finished_with_error)
    }

  # ── writes ───────────────────────────────────────────────────────────────────

  defp apply_write(s, sender, to, method, args) do
    case Map.get(s.contracts, to) do
      %{type: :factory} = f -> factory_write(s, f, sender, to, method, args)
      %{type: :source_check} = c -> sc_write(s, c, to, method, args)
      %{type: :oracle} = o -> oracle_write(s, o, sender, to, method, args)
      nil -> {{:revert, "no contract at #{to}"}, s}
    end
  end

  defp factory_write(s, f, sender, to, "create_oracle", [kind, params]) do
    cond do
      kind not in IntelligentOracle.kinds() ->
        {{:revert, "[EXPECTED] Unknown kind."}, s}

      Map.has_key?(params, "owner") ->
        {{:revert, "[EXPECTED] params must not set owner; the caller is the owner."}, s}

      true ->
        addr =
          norm(
            "0x" <> String.pad_leading(Integer.to_string(1000 + length(f.oracles), 16), 40, "0")
          )

        oracle = new_oracle(kind, params, sender)

        f = %{
          f
          | oracles:
              f.oracles ++
                [
                  %{
                    "address" => addr,
                    "kind" => kind,
                    "owner" => sender,
                    "prediction_market_id" => params["prediction_market_id"]
                  }
                ]
        }

        {:ok, %{s | contracts: s.contracts |> Map.put(to, f) |> Map.put(addr, oracle)}}
    end
  end

  defp factory_write(s, _f, _sender, _to, m, _a), do: {{:revert, "unknown method #{m}"}, s}

  defp new_oracle(kind, p, owner) do
    {:ok, at} = Genswarms.Oracle.Time.unix(p["resolution_date"])

    %{
      type: :oracle,
      resolution_at: at,
      dict:
        Map.merge(p, %{
          "contract_version" => "2.0.0",
          "kind" => kind,
          "owner" => owner,
          "status" => "Active",
          "outcome" => "",
          "outcome_code" => 0,
          "analysis" => "",
          "source_url" => "",
          "void_kind" => "",
          "void_reason" => "",
          "void_announced_at" => "",
          "void_executable_at" => "",
          "admin_log" => [],
          "attempts" => [],
          "attempt_count" => 0,
          "anchor_url" => "",
          "resolution_mode" =>
            p["resolution_mode"] ||
              if(kind == "tweet_proxy", do: "event_before_deadline", else: "not_before_date")
        })
    }
  end

  defp oracle_write(s, o, sender, addr, method, args) do
    d = o.dict
    owner? = IntelligentOracle.same_address?(sender, d["owner"])
    final? = IntelligentOracle.status_final?(d["status"])
    now = now(s)

    case {method, args} do
      {"set_anchor", [url]} ->
        cond do
          not owner? -> revert(s, "[EXPECTED] unauthorized")
          d["anchor_url"] != "" -> revert(s, "[EXPECTED] Anchor already set.")
          true -> put_dict(s, addr, o, %{"anchor_url" => url})
        end

      {"resolve_with_attempt", [url, key]} ->
        existing = Enum.find(d["attempts"], &(&1["attempt_key"] == key))

        cond do
          not (owner? or d["resolve_policy"] == "anyone") ->
            revert(s, "[EXPECTED] unauthorized")

          existing && existing["evidence_url"] == url ->
            {:ok, s}

          existing ->
            revert(s, "[EXPECTED] attempt_key already used for different evidence.")

          final? ->
            revert(s, "[EXPECTED] Oracle is already final.")

          d["resolution_mode"] == "not_before_date" and now < o.resolution_at ->
            revert(s, "[EXPECTED] Cannot resolve before the resolution date.")

          d["kind"] == "tweet_proxy" and url == d["no_event_sentinel"] and
              d["no_event_sentinel"] != "" ->
            if now >= o.resolution_at,
              do: record_attempt(s, addr, o, key, url, d["no_event_outcome"], sender, now),
              else:
                revert(
                  s,
                  "[EXPECTED] No-event resolution is only valid at or after the deadline."
                )

          d["kind"] == "tweet_proxy" and d["anchor_url"] == "" ->
            revert(s, "[EXPECTED] Anchor must be set before resolve.")

          d["kind"] == "web" and d["data_source_domains"] != [] and
              not IntelligentOracle.host_allowed?(url, d["data_source_domains"]) ->
            revert(s, "[EXPECTED] The evidence URL does not match an allowed domain.")

          true ->
            {verdict, s} = pop_verdict(s, d["prediction_market_id"])

            case verdict do
              {:revert, msg} -> revert(s, msg)
              outcome -> record_attempt(s, addr, o, key, url, outcome, sender, now)
            end
        end

      {"announce_void", [reason]} ->
        cond do
          not owner? ->
            revert(s, "[EXPECTED] unauthorized")

          d["allow_admin_void"] != true ->
            revert(s, "[EXPECTED] Admin void is not enabled.")

          final? ->
            revert(s, "[EXPECTED] Oracle is already final.")

          d["void_announced_at"] != "" ->
            revert(s, "[EXPECTED] A void is already announced.")

          true ->
            put_dict(s, addr, o, %{
              "void_reason" => reason,
              "void_announced_at" => iso(now),
              "void_executable_at" => iso(now + (d["void_delay_seconds"] || 0)),
              "admin_log" =>
                d["admin_log"] ++ [%{"action" => "announce_void", "reason" => reason}]
            })
        end

      {"cancel_void", []} ->
        cond do
          not owner? ->
            revert(s, "[EXPECTED] unauthorized")

          d["void_announced_at"] == "" ->
            revert(s, "[EXPECTED] No void is announced.")

          true ->
            put_dict(s, addr, o, %{
              "void_announced_at" => "",
              "void_executable_at" => "",
              "void_reason" => ""
            })
        end

      {"execute_void", []} ->
        {:ok, exec_at} =
          if d["void_executable_at"] == "",
            do: {:ok, nil},
            else: Genswarms.Oracle.Time.unix(d["void_executable_at"])

        cond do
          not owner? ->
            revert(s, "[EXPECTED] unauthorized")

          final? ->
            revert(s, "[EXPECTED] Oracle is already final.")

          is_nil(exec_at) ->
            revert(s, "[EXPECTED] No void is announced.")

          now < exec_at ->
            revert(s, "[EXPECTED] The void delay has not passed.")

          true ->
            put_dict(s, addr, o, %{
              "status" => "Void",
              "outcome" => "UNDETERMINED",
              "outcome_code" => IntelligentOracle.void_code(),
              "void_kind" => "admin"
            })
        end

      {"expire", []} ->
        after_s = d["refund_after_seconds"] || 0

        cond do
          final? ->
            revert(s, "[EXPECTED] Oracle is already final.")

          after_s <= 0 or now < o.resolution_at + after_s ->
            revert(s, "[EXPECTED] The refund window has not passed.")

          true ->
            put_dict(s, addr, o, %{
              "status" => "Void",
              "outcome" => "UNDETERMINED",
              "outcome_code" => IntelligentOracle.void_code(),
              "void_kind" => "expired"
            })
        end

      _ ->
        revert(s, "unknown method #{method}")
    end
  end

  defp record_attempt(s, addr, o, key, url, outcome, sender, now) do
    d = o.dict
    outs = d["potential_outcomes"]
    canon = Enum.find(outs, &(String.downcase(&1) == String.downcase(to_string(outcome))))

    {status, attempt_status, final_outcome, code} =
      cond do
        canon != nil ->
          {"Resolved", "resolved", canon, Enum.find_index(outs, &(&1 == canon)) + 1}

        String.upcase(to_string(outcome)) == "UNDETERMINED" ->
          {"Active", "undetermined", "UNDETERMINED", 0}

        true ->
          {"Error", "error", "ERROR", 0}
      end

    analysis = Jason.encode!(%{"outcome" => final_outcome, "reasoning" => "mock verdict"})

    attempt = %{
      "attempt_key" => key,
      "evidence_url" => url,
      "source_url" => url,
      "outcome" => final_outcome,
      "status" => attempt_status,
      "analysis" => analysis,
      "evidence_text" => "",
      "recorded_at" => iso(now),
      "caller" => sender
    }

    put_dict(s, addr, o, %{
      "status" => status,
      "outcome" => final_outcome,
      "outcome_code" => code,
      "analysis" => analysis,
      "source_url" => url,
      "attempts" => d["attempts"] ++ [attempt],
      "attempt_count" => length(d["attempts"]) + 1
    })
  end

  defp sc_write(s, c, to, "check", [url, claim]) do
    status = s.source_verdict_fn.(url, claim)

    case status do
      {:revert, msg} ->
        revert(s, msg)

      status ->
        row = %{
          "url" => url,
          "claim" => claim,
          "key" => {SourceCheck.canonical_url(url), SourceCheck.normalize_claim(claim)},
          "status" => status,
          "why" => "mock",
          "checked_at" => iso(now(s))
        }

        {:ok, put_in(s.contracts[to], %{c | checks: c.checks ++ [row]})}
    end
  end

  defp sc_write(s, _c, _to, m, _a), do: revert(s, "unknown method #{m}")

  defp revert(s, msg), do: {{:revert, msg}, s}

  defp put_dict(s, addr, o, changes),
    do: {:ok, put_in(s.contracts[addr], %{o | dict: Map.merge(o.dict, changes)})}

  defp pop_verdict(s, market_id) do
    cond do
      match?([_ | _], s.verdicts[market_id]) ->
        [v | rest] = s.verdicts[market_id]
        {v, put_in(s.verdicts[market_id], rest)}

      match?([_ | _], s.verdicts[:global]) ->
        [v | rest] = s.verdicts[:global]
        {v, put_in(s.verdicts[:global], rest)}

      true ->
        {s.default_verdict, s}
    end
  end

  # ── reads ────────────────────────────────────────────────────────────────────

  defp do_read(s, to, method, args) do
    case {Map.get(s.contracts, to), method, args} do
      {nil, _, _} ->
        {:error, {:gen_call_failed, "no contract"}}

      {%{type: :factory, oracles: os}, "get_oracle_count", []} ->
        {:ok, length(os)}

      {%{type: :factory, oracles: os}, "get_oracle", [i]} ->
        at(os, i)

      {%{type: :factory, oracles: os}, "get_contract_addresses", []} ->
        {:ok, Enum.map(os, & &1["address"])}

      {%{type: :oracle, dict: d}, "get_dict", []} ->
        {:ok, d}

      {%{type: :oracle, dict: d}, "get_status", []} ->
        {:ok, d["status"]}

      {%{type: :oracle, dict: d}, "get_outcome", []} ->
        {:ok, d["outcome"]}

      {%{type: :oracle, dict: d}, "get_outcome_code", []} ->
        {:ok, d["outcome_code"]}

      {%{type: :oracle, dict: d}, "get_attempt_count", []} ->
        {:ok, length(d["attempts"])}

      {%{type: :oracle, dict: d}, "get_attempt", [i]} ->
        at(d["attempts"], i)

      {%{type: :source_check, checks: cs}, "get_check_count", []} ->
        {:ok, length(cs)}

      {%{type: :source_check, checks: cs}, "get_check", [i]} ->
        at(Enum.map(cs, &Map.delete(&1, "key")), i)

      {%{type: :source_check, checks: cs}, "get_verdict", [url, claim]} ->
        {:ok, verdict(cs, url, claim)}

      {%{type: :source_check}, "get_statuses", []} ->
        {:ok, SourceCheck.statuses()}

      _ ->
        {:error, {:gen_call_failed, "unknown method #{method}"}}
    end
  end

  defp verdict(checks, url, claim) do
    key = {SourceCheck.canonical_url(url), SourceCheck.normalize_claim(claim)}

    checks
    |> Enum.with_index()
    |> Enum.filter(fn {c, _} -> c["key"] == key end)
    |> List.last()
    |> case do
      nil ->
        %{"found" => false, "status" => "", "why" => "", "checked_at" => "", "index" => -1}

      {c, i} ->
        %{
          "found" => true,
          "status" => c["status"],
          "why" => c["why"],
          "checked_at" => c["checked_at"],
          "index" => i
        }
    end
  end

  defp at(list, i) when is_integer(i) and i >= 0 and i < length(list), do: {:ok, Enum.at(list, i)}
  defp at(_list, _i), do: {:error, {:gen_call_failed, "index out of range"}}

  defp now(%{now: nil, now_fn: f}), do: f.()
  defp now(%{now: n}), do: n

  defp iso(unix), do: Genswarms.Oracle.Time.iso(unix)
  defp norm(addr) when is_binary(addr), do: String.downcase(addr)
  defp norm(other), do: other

  defp address_for(tx_id),
    do: "0x" <> String.slice(String.replace_prefix(tx_id, "0x", ""), -40, 40)
end
