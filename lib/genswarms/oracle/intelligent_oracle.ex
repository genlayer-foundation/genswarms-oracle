defmodule Genswarms.Oracle.IntelligentOracle do
  @moduledoc """
  **Every** assumption about the Intelligent Oracle v2 ABI lives in this module
  (`genlayerlabs/intelligent-oracle`, branch `v2-contracts`,
  `intelligent-contracts/CONTRACT_API.md`, `contract_version` 2.0.0). When the contract
  surface changes, this is the file to adjust; nothing else names a contract method.

  Factory: `create_oracle(kind, params) -> address` (caller becomes owner; the child
  deploy runs once the create tx is finalized), `get_oracle_count()`,
  `get_oracle(i) -> %{address, kind, owner, prediction_market_id}`.

  Oracle: `resolve_with_attempt(evidence_url, attempt_key)`, `set_anchor(url)`
  (`tweet_proxy`), `announce_void(reason)`, `cancel_void()`, `execute_void()`,
  `expire()`, views `get_status()`, `get_dict()`, `get_attempt_count()`,
  `get_attempt(i)`.

  Status: `Active` (not final; after an attempt `outcome` is `UNDETERMINED`), `Error`
  (last verdict `ERROR` or unlisted; resolving again is allowed), `Resolved` (final),
  `Void` (final, no winner, `void_kind` `admin` | `expired`).
  """

  @status_active "Active"
  @status_error "Error"
  @status_resolved "Resolved"
  @status_void "Void"
  @undetermined "UNDETERMINED"

  @void_code 340_282_366_920_938_463_463_374_607_431_768_211_455

  @kinds ~w(web tweet_proxy)
  @max_attempt_key 200
  @max_id 200
  @max_text 4000
  @max_outcomes 64
  @max_rules 50
  @max_seconds 10 * 365 * 24 * 3600
  @policies ~w(owner allowlist anyone anyone_after_grace)
  @modes ~w(not_before_date event_before_deadline)

  @post_url ~r/^https:\/\/(?:www\.|mobile\.)?(?:x|twitter)\.com\/([A-Za-z0-9_]{1,15})\/status\/(\d{1,25})(?:[\/?#].*)?$/
  @handle ~r/^[A-Za-z0-9_]{1,15}$/

  def kinds, do: @kinds
  def policies, do: @policies
  def resolution_modes, do: @modes
  def void_code, do: @void_code
  def undetermined, do: @undetermined
  def max_attempt_key, do: @max_attempt_key
  def max_id, do: @max_id
  def max_text, do: @max_text
  def max_outcomes, do: @max_outcomes
  def max_rules, do: @max_rules
  def max_seconds, do: @max_seconds

  # ── calls ─────────────────────────────────────────────────────────────────────

  @doc "Factory create: `{method, args}`."
  def create_call(kind, params) when kind in @kinds and is_map(params),
    do: {"create_oracle", [kind, params]}

  def resolve_call(evidence_url, attempt_key),
    do: {"resolve_with_attempt", [evidence_url || "", attempt_key]}

  def set_anchor_call(anchor_url), do: {"set_anchor", [anchor_url]}
  def announce_void_call(reason), do: {"announce_void", [reason]}
  def cancel_void_call, do: {"cancel_void", []}
  def execute_void_call, do: {"execute_void", []}
  def expire_call, do: {"expire", []}

  # ── params (neutral spec → constructor keyword arguments) ─────────────────────

  @doc """
  Constructor keyword arguments for `create_oracle(kind, params)` from a normalised
  neutral spec (`Genswarms.Oracle.Spec.Neutral.normalize/2`). `owner` is never set: the
  factory sets it to the caller.
  """
  def params(%{"kind" => "web"} = s) do
    common(s)
    |> Map.merge(%{
      "data_source_domains" => s["sources"]["domains"] || [],
      "resolution_urls" => s["sources"]["urls"] || []
    })
    |> put_present("resolution_mode", s["resolution_mode"])
  end

  def params(%{"kind" => "tweet_proxy"} = s) do
    common(s)
    |> Map.merge(%{
      "target_handle" => s["target_handle"],
      "evidence_proxy_url" => s["evidence_proxy_url"],
      "anchor_required" => true,
      "no_event_sentinel" => s["no_event_sentinel"] || ""
    })
    |> put_present("resolution_mode", s["resolution_mode"])
  end

  defp common(s) do
    %{
      "prediction_market_id" => s["id"],
      "title" => s["title"],
      "description" => s["description"],
      "potential_outcomes" => s["outcomes"],
      "rules" => s["rules"],
      "resolution_date" => s["resolution_date"],
      "no_event_outcome" => s["no_event_outcome"] || "",
      "resolve_policy" => s["resolve_policy"] || "owner",
      "resolvers" => s["resolvers"] || [],
      "grace_seconds" => s["grace_seconds"] || 0,
      "allow_admin_void" => s["allow_admin_void"] == true,
      "void_delay_seconds" => s["void_delay_seconds"] || 0,
      "refund_after_seconds" => s["refund_after_seconds"] || 0
    }
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, ""), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  @doc "Evidence-proxy URL template for `tweet_proxy` (`{url}` = encoded permalink)."
  def proxy_template(base_url) when is_binary(base_url),
    do: String.trim_trailing(base_url, "/") <> "/by-url?url={url}"

  # ── registry ──────────────────────────────────────────────────────────────────

  @doc """
  Find the oracle a create produced, by scanning the factory registry newest first for
  `prediction_market_id == market_id` and `owner == owner` (case-insensitive). The
  create's return value is only in the consensus result, so the registry is the source
  of truth (design open question 3).

  `read` is `fn method, args -> {:ok, value} | {:error, _} end` bound to the factory.
  Returns `{:ok, address}` | `:not_found` | `{:error, reason}`.
  """
  def find_created(read, market_id, owner, opts \\ []) do
    scan = Keyword.get(opts, :scan, 50)

    with {:ok, count} when is_integer(count) <- read.("get_oracle_count", []) do
      lo = max(count - scan, 0)

      Enum.reduce_while((count - 1)..lo//-1, :not_found, fn i, acc ->
        case read.("get_oracle", [i]) do
          {:ok, %{"prediction_market_id" => ^market_id, "owner" => o, "address" => a}}
          when is_binary(o) and is_binary(a) ->
            if same_address?(o, owner), do: {:halt, {:ok, a}}, else: {:cont, acc}

          {:ok, _other} ->
            {:cont, acc}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)
      |> case do
        :not_found when count == 0 -> :not_found
        other -> other
      end
    else
      {:ok, other} -> {:error, {:unexpected_count, other}}
      {:error, _} = e -> e
    end
  end

  @doc """
  Check a freshly created oracle's `get_dict` against what was asked for. Returns `:ok`
  or `{:error, {:mismatch, field}}`.
  """
  def verify_created(dict, %{"id" => id, "kind" => kind}, owner) when is_map(dict) do
    cond do
      dict["prediction_market_id"] != id -> {:error, {:mismatch, "prediction_market_id"}}
      dict["kind"] not in [nil, kind] -> {:error, {:mismatch, "kind"}}
      not same_address?(dict["owner"], owner) -> {:error, {:mismatch, "owner"}}
      true -> :ok
    end
  end

  def verify_created(_dict, _spec, _owner), do: {:error, :not_a_dict}

  # ── reading an outcome ────────────────────────────────────────────────────────

  @doc """
  Interpret `get_dict()` for a keeper that sent `resolve_with_attempt(_, attempt_key)`.

    * `{:resolved, %{outcome, outcome_index, outcome_code, analysis, source_url}}` — final
    * `{:void, %{void_kind, void_reason, outcome_code}}` — final, refund
    * `{:undetermined, %{analysis, status}}` — our attempt (or the last one) recorded
      `UNDETERMINED`, or the status is `Error`; the oracle is still open
    * `:pending` — our attempt is not recorded yet and the oracle is not final

  Trusts the contract's stored status, never the leader's output (S4).
  """
  def interpret(dict, attempt_key) when is_map(dict) do
    status = dict["status"]
    attempt = find_attempt(dict, attempt_key)

    cond do
      status == @status_resolved ->
        outcome = dict["outcome"]

        {:resolved,
         %{
           outcome: outcome,
           outcome_index: Enum.find_index(dict["potential_outcomes"] || [], &(&1 == outcome)),
           outcome_code: dict["outcome_code"],
           analysis: decode_json(dict["analysis"]),
           source_url: dict["source_url"],
           by_attempt: attempt && attempt["attempt_key"]
         }}

      status == @status_void ->
        {:void,
         %{
           void_kind: dict["void_kind"],
           void_reason: dict["void_reason"],
           outcome_code: dict["outcome_code"] || @void_code
         }}

      attempt != nil ->
        {:undetermined,
         %{
           status: attempt["status"],
           outcome: attempt["outcome"],
           analysis: decode_json(attempt["analysis"]),
           source_url: attempt["source_url"]
         }}

      true ->
        :pending
    end
  end

  def interpret(_dict, _attempt_key), do: {:error, :not_a_dict}

  defp find_attempt(dict, key) do
    dict
    |> Map.get("attempts", [])
    |> List.wrap()
    |> Enum.find(&(is_map(&1) and &1["attempt_key"] == key))
  end

  def status_final?(status), do: status in [@status_resolved, @status_void]
  def status_active?(status), do: status in [@status_active, @status_error]

  @doc "`void_executable_at` (unix seconds) from `get_dict`, when announced."
  def void_executable_at(dict) when is_map(dict) do
    case dict["void_executable_at"] do
      n when is_integer(n) and n > 0 ->
        n

      s when is_binary(s) and s != "" ->
        case Genswarms.Oracle.Time.unix(s) do
          {:ok, n} -> n
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def void_executable_at(_), do: nil

  # ── evidence rules mirrored from the contract ─────────────────────────────────

  @doc "Contract `_normalize_domain`: host, lower case, port and leading `www.` dropped."
  def normalize_domain(value) do
    raw = value |> to_string() |> String.trim() |> String.downcase()

    if raw == "" do
      ""
    else
      candidate =
        if Regex.match?(~r/^[a-z][a-z0-9+\-.]*:\/\//, raw), do: raw, else: "https://" <> raw

      uri = URI.parse(candidate)
      host = (uri.host || "") |> String.split("@") |> List.last() |> String.trim_trailing(".")

      case host do
        "www." <> rest -> rest
        h -> h
      end
    end
  end

  @doc "Contract `_domain_allowed`: the URL's host is an allowed domain or a subdomain of one."
  def host_allowed?(url, domains) when is_binary(url) and is_list(domains) do
    host = normalize_domain(url)
    allowed = Enum.map(domains, &normalize_domain/1)
    host != "" and Enum.any?(allowed, &(host == &1 or String.ends_with?(host, "." <> &1)))
  end

  def host_allowed?(_url, _domains), do: false

  @doc "`{:ok, {handle, post_id}}` for an X post permalink the `tweet_proxy` kind accepts."
  def parse_post_url(url) when is_binary(url) do
    case Regex.run(@post_url, String.trim(url)) do
      [_, handle, id] -> {:ok, {handle, id}}
      _ -> :error
    end
  end

  def parse_post_url(_), do: :error

  def valid_handle?(handle) when is_binary(handle), do: Regex.match?(@handle, handle)
  def valid_handle?(_), do: false

  def same_address?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  def same_address?(_, _), do: false

  defp decode_json(s) when is_binary(s) and s != "" do
    case Jason.decode(s) do
      {:ok, v} -> v
      _ -> s
    end
  end

  defp decode_json(other), do: other
end
