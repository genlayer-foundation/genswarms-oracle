defmodule Genswarms.Oracle.Spec.Neutral do
  @moduledoc """
  The neutral oracle spec: a product-free JSON shape for one Intelligent Oracle v2
  market, accepted by the runner's headless intake API (A2) and its MCP server.

      {
        "id": "m-42",                         // your id; becomes prediction_market_id
        "kind": "web",                        // "web" | "tweet_proxy"
        "title": "Who wins the final?",
        "description": "Resolves on the official result page.",
        "outcomes": ["Team A", "Team B", "Draw"],
        "rules": ["The official final score decides; extra time counts."],
        "resolution_date": "2027-07-20T22:00:00Z",
        "sources": {"domains": ["example.org"]},   // web: domains XOR urls
        "target_handle": "someaccount",       // tweet_proxy only
        "no_event_outcome": "No",             // required for tweet_proxy
        "resolution_mode": "not_before_date", // optional, kind default otherwise
        "resolve_policy": "owner",            // owner | allowlist | anyone | anyone_after_grace
        "resolvers": [], "grace_seconds": 0,
        "allow_admin_void": false, "void_delay_seconds": 0,
        "refund_after_seconds": 0,
        "metadata": {}                        // opaque, kept off chain
      }

  Validation mirrors the contract's creation-time checks (so a bad spec fails before a
  transaction is paid for) plus the keeper's own rules: source domains must be public
  host names and not on the deny-list; source URLs must pass the URL gate.

  Options: `blocklist:` (`%SourceBlocklist{}`), `resolver:` (DNS for the URL gate;
  `nil` checks URL syntax and host names only), `now_s:` with `require_future: true`
  (reject a resolution date in the past), `no_event_sentinel:` (default `"no-event"`).
  """

  @behaviour Genswarms.Oracle.Spec

  alias Genswarms.Oracle.{IntelligentOracle, SourceBlocklist, Spec, Strategy, Time, UrlGate}

  @id ~r/^[A-Za-z0-9][A-Za-z0-9._:\-]{0,199}$/
  @default_sentinel "no-event"

  @impl true
  def normalize(raw, opts \\ [])

  def normalize(raw, opts) when is_map(raw) do
    raw = stringify(raw)
    kind = raw["kind"] || "web"

    {spec, errors} =
      {%{"kind" => kind}, []}
      |> field("id", fn -> id(raw["id"]) end)
      |> field("kind", fn ->
        if kind in IntelligentOracle.kinds(),
          do: {:ok, kind},
          else: {:error, "kind must be one of: #{Enum.join(IntelligentOracle.kinds(), ", ")}"}
      end)
      |> field("title", fn -> text(raw["title"], "title") end)
      |> field("description", fn -> text(raw["description"], "description") end)
      |> field("outcomes", fn -> check_outcomes(raw["outcomes"]) end)
      |> field("rules", fn -> check_rules(raw["rules"]) end)
      |> field("resolution_date", fn -> date(raw["resolution_date"], opts) end)
      |> field("resolution_mode", fn -> mode(raw["resolution_mode"], kind) end)
      |> field("resolve_policy", fn -> policy(raw["resolve_policy"]) end)
      |> field("resolvers", fn -> resolvers(raw["resolvers"]) end)
      |> field("grace_seconds", fn -> seconds(raw["grace_seconds"], "grace_seconds") end)
      |> field("allow_admin_void", fn -> bool(raw["allow_admin_void"]) end)
      |> field("void_delay_seconds", fn ->
        seconds(raw["void_delay_seconds"], "void_delay_seconds")
      end)
      |> field("refund_after_seconds", fn ->
        seconds(raw["refund_after_seconds"], "refund_after_seconds")
      end)
      |> field("metadata", fn -> metadata(raw["metadata"]) end)

    {spec, errors} =
      case kind do
        "web" ->
          {spec, errors}
          |> field("sources", fn -> check_sources(raw["sources"], opts) end)
          |> field("no_event_outcome", fn ->
            no_event(raw["no_event_outcome"], raw["outcomes"], false)
          end)

        "tweet_proxy" ->
          {Map.put(spec, "sources", %{"domains" => [], "urls" => []}), errors}
          |> field("target_handle", fn -> handle(raw["target_handle"]) end)
          |> field("no_event_outcome", fn ->
            no_event(raw["no_event_outcome"], raw["outcomes"], true)
          end)
          |> field("no_event_sentinel", fn ->
            {:ok,
             raw["no_event_sentinel"] || Keyword.get(opts, :no_event_sentinel, @default_sentinel)}
          end)

        _ ->
          {spec, errors}
      end

    errors = errors ++ cross_checks(spec)

    case errors do
      [] -> {:ok, spec}
      _ -> {:error, Enum.reverse(errors)}
    end
  end

  def normalize(_raw, _opts), do: {:error, [err("spec", "must be a JSON object")]}

  # ── behaviour ─────────────────────────────────────────────────────────────────

  @impl true
  def strategy(%{"kind" => "tweet_proxy"}), do: Strategy.NextEvent
  def strategy(_), do: Strategy.EndDate

  @impl true
  def create_params(%{"kind" => "tweet_proxy"} = s, ctx) do
    case Map.get(ctx, :evidence_proxy_url) do
      url when is_binary(url) and url != "" ->
        spec = Map.put(s, "evidence_proxy_url", IntelligentOracle.proxy_template(url))
        {:ok, "tweet_proxy", IntelligentOracle.params(spec)}

      _ ->
        {:error, :evidence_proxy_url_not_configured}
    end
  end

  def create_params(s, _ctx), do: {:ok, s["kind"], IntelligentOracle.params(s)}

  @impl true
  def deadline(s), do: Time.unix(s["resolution_date"])

  @impl true
  def outcomes(s), do: s["outcomes"] || []

  # fixed URLs live in the oracle: resolve with "" so it reads them. With domains the
  # first automatic attempt reads the first domain's homepage; deep pages come from the
  # evidence window (submitters or the optional finder agent).
  @impl true
  def initial_evidence_url(%{"sources" => %{"urls" => [_ | _]}}), do: {:ok, ""}
  def initial_evidence_url(%{"sources" => %{"domains" => [d | _]}}), do: {:ok, "https://#{d}/"}
  def initial_evidence_url(_), do: {:error, :missing_evidence}

  # The evidence window accepts URLs only for domain_evidence_url oracles: a fixed_urls
  # oracle reverts any non-empty evidence URL.
  @impl true
  def accepted_domains(%{"kind" => "web", "sources" => %{"domains" => ds}}) when is_list(ds),
    do: ds

  def accepted_domains(_), do: []

  @impl true
  def claim(s), do: Spec.claim_text(s["title"], s["description"], s["rules"])

  @impl true
  def sources(%{"sources" => src}) do
    Enum.map(src["domains"] || [], &{:domain, &1}) ++ Enum.map(src["urls"] || [], &{:url, &1})
  end

  def sources(_), do: []

  @impl true
  def allow_admin_void?(s), do: s["allow_admin_void"] == true

  @impl true
  def target_handle(s), do: s["target_handle"]

  @impl true
  def no_event_sentinel(s), do: s["no_event_sentinel"]

  # ── field validators ─────────────────────────────────────────────────────────

  defp field({spec, errors}, name, fun) do
    case fun.() do
      {:ok, nil} -> {spec, errors}
      {:ok, value} -> {Map.put(spec, name, value), errors}
      {:error, msg} -> {spec, [err(name, msg) | errors]}
    end
  end

  defp err(field, msg), do: %{"field" => field, "message" => msg}

  defp id(v) when is_binary(v) do
    if Regex.match?(@id, v),
      do: {:ok, v},
      else: {:error, "must match #{inspect(Regex.source(@id))}"}
  end

  defp id(v) when is_integer(v) and v >= 0, do: {:ok, Integer.to_string(v)}
  defp id(_), do: {:error, "is required"}

  defp text(v, _name) when is_binary(v) do
    v = String.trim(v)

    cond do
      v == "" -> {:error, "is required"}
      String.length(v) > IntelligentOracle.max_text() -> {:error, "is too long"}
      true -> {:ok, v}
    end
  end

  defp text(_, _), do: {:error, "is required"}

  defp check_outcomes(list) when is_list(list) do
    outs = Enum.map(list, &(&1 |> to_string() |> String.trim()))
    reserved = ["UNDETERMINED", "ERROR"]

    cond do
      length(outs) < 2 ->
        {:error, "needs at least two outcomes"}

      length(outs) > IntelligentOracle.max_outcomes() ->
        {:error, "has too many outcomes"}

      Enum.any?(outs, &(&1 == "")) ->
        {:error, "must not be empty"}

      Enum.any?(outs, &(String.length(&1) > IntelligentOracle.max_text())) ->
        {:error, "an outcome is too long"}

      length(Enum.uniq_by(outs, &String.downcase/1)) != length(outs) ->
        {:error, "must be unique (case-insensitive)"}

      Enum.any?(outs, &(String.upcase(&1) in reserved)) ->
        {:error, "UNDETERMINED and ERROR are reserved"}

      true ->
        {:ok, outs}
    end
  end

  defp check_outcomes(_), do: {:error, "must be a list"}

  defp check_rules(r) when is_binary(r), do: check_rules([r])

  defp check_rules(list) when is_list(list) do
    rs = list |> Enum.map(&(&1 |> to_string() |> String.trim())) |> Enum.reject(&(&1 == ""))

    cond do
      rs == [] ->
        {:error, "needs at least one rule"}

      length(rs) > IntelligentOracle.max_rules() ->
        {:error, "has too many rules"}

      Enum.any?(rs, &(String.length(&1) > IntelligentOracle.max_text())) ->
        {:error, "a rule is too long"}

      true ->
        {:ok, rs}
    end
  end

  defp check_rules(_), do: {:error, "must be a list"}

  defp date(v, opts) when is_binary(v) do
    case Time.unix(v) do
      {:ok, unix} ->
        now = Keyword.get(opts, :now_s)

        if Keyword.get(opts, :require_future, false) and is_integer(now) and unix <= now,
          do: {:error, "must be in the future"},
          else: {:ok, String.trim(v)}

      _ ->
        {:error, "must be an ISO 8601 date or datetime"}
    end
  end

  defp date(_, _), do: {:error, "is required"}

  defp mode(nil, _), do: {:ok, nil}

  defp mode(m, _kind) when is_binary(m) do
    if m in IntelligentOracle.resolution_modes(),
      do: {:ok, m},
      else: {:error, "must be one of: #{Enum.join(IntelligentOracle.resolution_modes(), ", ")}"}
  end

  defp mode(_, _), do: {:error, "must be a string"}

  defp policy(nil), do: {:ok, "owner"}

  defp policy(p) when is_binary(p) do
    if p in IntelligentOracle.policies(),
      do: {:ok, p},
      else: {:error, "must be one of: #{Enum.join(IntelligentOracle.policies(), ", ")}"}
  end

  defp policy(_), do: {:error, "must be a string"}

  defp resolvers(nil), do: {:ok, []}

  defp resolvers(list) when is_list(list) do
    if length(list) <= 50 and
         Enum.all?(list, &(is_binary(&1) and Regex.match?(~r/^0x[0-9a-fA-F]{40}$/, &1))),
       do: {:ok, list},
       else: {:error, "must be at most 50 0x addresses"}
  end

  defp resolvers(_), do: {:error, "must be a list"}

  defp seconds(nil, _), do: {:ok, 0}

  defp seconds(n, _) when is_integer(n) and n >= 0 do
    if n <= IntelligentOracle.max_seconds(), do: {:ok, n}, else: {:error, "is out of range"}
  end

  defp seconds(_, _), do: {:error, "must be a non-negative integer"}

  defp bool(nil), do: {:ok, false}
  defp bool(b) when is_boolean(b), do: {:ok, b}
  defp bool(_), do: {:error, "must be a boolean"}

  defp metadata(nil), do: {:ok, %{}}
  defp metadata(m) when is_map(m), do: {:ok, m}
  defp metadata(_), do: {:error, "must be an object"}

  defp handle(h) when is_binary(h) do
    h = h |> String.trim() |> String.trim_leading("@")

    if IntelligentOracle.valid_handle?(h),
      do: {:ok, h},
      else: {:error, "must be 1-15 of [A-Za-z0-9_]"}
  end

  defp handle(_), do: {:error, "is required for tweet_proxy"}

  defp no_event(nil, _outs, false), do: {:ok, nil}
  defp no_event(nil, _outs, true), do: {:error, "is required for tweet_proxy"}
  defp no_event("", outs, req), do: no_event(nil, outs, req)

  defp no_event(v, outs, _req) when is_binary(v) and is_list(outs) do
    case Enum.find(outs, &(String.downcase(to_string(&1)) == String.downcase(v))) do
      nil -> {:error, "must be one of the outcomes"}
      o -> {:ok, o}
    end
  end

  defp no_event(_, _, _), do: {:error, "must be one of the outcomes"}

  defp check_sources(%{} = src, opts) do
    src = stringify(src)
    domains = List.wrap(src["domains"])
    urls = List.wrap(src["urls"])
    blocklist = Keyword.get(opts, :blocklist) || SourceBlocklist.disabled()

    cond do
      domains != [] and urls != [] ->
        {:error, "use domains or urls, not both"}

      domains == [] and urls == [] ->
        {:error, "needs domains or urls"}

      domains != [] ->
        normalized = Enum.map(domains, &IntelligentOracle.normalize_domain/1)

        cond do
          length(domains) > 20 ->
            {:error, "at most 20 domains"}

          Enum.any?(normalized, &(SourceBlocklist.normalize_domain(&1) == "")) ->
            {:error, "domains must be public host names like example.com"}

          bad = Enum.find(normalized, &(not SourceBlocklist.allowed?(blocklist, &1))) ->
            {:error, "domain #{bad} is on the deny-list"}

          true ->
            {:ok, %{"domains" => Enum.uniq(normalized), "urls" => []}}
        end

      true ->
        cond do
          length(urls) > 10 ->
            {:error, "at most 10 urls"}

          true ->
            resolver = Keyword.get(opts, :resolver) || fn _ -> {:ok, [{1, 1, 1, 1}]} end

            Enum.reduce_while(urls, {:ok, []}, fn u, {:ok, acc} ->
              case UrlGate.gate_url(to_string(u), resolver, blocklist: blocklist) do
                {:ok, %{url: url}} -> {:cont, {:ok, acc ++ [url]}}
                {:error, reason} -> {:halt, {:error, "#{u}: #{reason}"}}
              end
            end)
            |> case do
              {:ok, list} -> {:ok, %{"domains" => [], "urls" => list}}
              e -> e
            end
        end
    end
  end

  defp check_sources(_, _), do: {:error, "must be an object with domains or urls"}

  defp cross_checks(spec) do
    []
    |> check(
      spec["resolve_policy"] == "allowlist" and spec["resolvers"] in [nil, []],
      "resolvers",
      "required for the allowlist policy"
    )
    |> check(
      spec["resolve_policy"] == "anyone_after_grace" and (spec["grace_seconds"] || 0) <= 0,
      "grace_seconds",
      "must be > 0 for anyone_after_grace"
    )
    |> check(
      spec["allow_admin_void"] == true and (spec["void_delay_seconds"] || 0) <= 0,
      "void_delay_seconds",
      "must be > 0 when allow_admin_void"
    )
    |> check(
      spec["resolution_mode"] == "event_before_deadline" and spec["no_event_outcome"] in [nil, ""],
      "no_event_outcome",
      "required for event_before_deadline"
    )
  end

  defp check(errors, true, f, m), do: [err(f, m) | errors]
  defp check(errors, _, _, _), do: errors

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
end
