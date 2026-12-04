defmodule Genswarms.Oracle.EvidenceWindow do
  @moduledoc """
  Evidence-window rules (S10), pure. After an `end_date` oracle comes back UNDETERMINED
  (or `Error`), the keeper keeps it open until `resolution_date + window_sec` and accepts
  evidence URLs from allowlisted submitters. If nothing settles it by then, the oracle is
  reported as a refund.

  Configuration (all optional):

  | Key | Default | Meaning |
  |---|---|---|
  | `enabled` | `true` | open windows at all |
  | `window_sec` | 7 days | window closes at `resolution_date + window_sec` |
  | `max_attempts` | 3 | submissions per submitter |
  | `cooldown_sec` | 300 | between one submitter's submissions |
  | `deadline_grace_sec` | 600 | deadline deferral while an attempt is in flight |
  | `max_deferrals` | 3 | then the deadline fires anyway |

  A window is a JSON map (string keys) stored on the job:
  `opened_at, deadline_at, attempt_seq, attempts_by_submitter, pending, last_undetermined,
  resolved_by, deadline_deferrals, deadline_fired`.

  Accepted URLs mirror the contract's `domain_evidence_url` rule (host is an allowed
  domain or a subdomain, `www.` ignored), plus https only, no userinfo, default port,
  and the URL gate (public addresses, deny-list). A URL the contract would revert never
  becomes the pending attempt, so it cannot wedge the window.
  """

  alias Genswarms.Oracle.IntelligentOracle

  @defaults %{
    enabled: true,
    window_sec: 7 * 24 * 3_600,
    max_attempts: 3,
    cooldown_sec: 5 * 60,
    deadline_grace_sec: 10 * 60,
    max_deferrals: 3
  }

  def defaults, do: @defaults

  def config(nil), do: @defaults
  def config(false), do: %{@defaults | enabled: false}
  def config(cfg) when is_list(cfg), do: config(Map.new(cfg))
  def config(cfg) when is_map(cfg), do: Map.merge(@defaults, Map.take(cfg, Map.keys(@defaults)))

  def deadline(resolution_at, cfg) when is_integer(resolution_at),
    do: resolution_at + config(cfg).window_sec

  def should_open?(domains, deadline_at, now, cfg) do
    cfg = config(cfg)
    cfg.enabled and domains != [] and is_integer(deadline_at) and deadline_at > now
  end

  def open(deadline_at, now) do
    %{
      "opened_at" => now,
      "deadline_at" => deadline_at,
      "attempt_seq" => 0,
      "attempts_by_submitter" => %{},
      "pending" => nil,
      "last_undetermined" => nil,
      "resolved_by" => nil,
      "deadline_deferrals" => 0,
      "deadline_fired" => false
    }
  end

  @doc """
  Decide on a submission. `gate` is `fn url -> {:ok, _} | {:error, reason} end` (the URL
  gate with the deny-list). Returns `{:accept, window, attempt}` or
  `{:reject, code, message}`; codes: `window_closed`, `attempt_in_flight`,
  `no_accepted_domains`, `domain_not_accepted`, `url_rejected`, `submission_limit`,
  `cooldown`.
  """
  def submit_plan(window, url, submitter, now, cfg, domains, gate) do
    cfg = config(cfg)
    deadline_at = window["deadline_at"]

    cond do
      is_integer(deadline_at) and now >= deadline_at ->
        {:reject, "window_closed", "The evidence window has closed."}

      window["pending"] != nil ->
        {:reject, "attempt_in_flight", "Another evidence URL is being checked for this oracle."}

      domains == [] ->
        {:reject, "no_accepted_domains", "This oracle accepts no evidence URLs."}

      not accepted_url?(url, domains) ->
        {:reject, "domain_not_accepted",
         "Evidence must come from the oracle's source domains: #{Enum.join(domains, ", ")}."}

      match?({:error, _}, gate.(url)) ->
        {:error, reason} = gate.(url)
        {:reject, "url_rejected", "URL rejected: #{reason}"}

      attempt_limit?(window, submitter, cfg) ->
        {:reject, "submission_limit", "This submitter reached the evidence submission limit."}

      cooldown?(window, submitter, now, cfg) ->
        {:reject, "cooldown", "Wait before submitting another evidence URL."}

      true ->
        record(window, url, submitter, now)
    end
  end

  defp record(window, url, submitter, now) do
    key = submitter_key(submitter)
    attempt = (window["attempt_seq"] || 0) + 1

    attempts =
      window
      |> Map.get("attempts_by_submitter", %{})
      |> Map.update(key, %{"count" => 1, "last_at" => now}, fn prev ->
        %{"count" => (prev["count"] || 0) + 1, "last_at" => now}
      end)

    window =
      window
      |> Map.put("attempt_seq", attempt)
      |> Map.put("attempts_by_submitter", attempts)
      |> Map.put("pending", %{
        "attempt" => attempt,
        "url" => url,
        "submitter" => submitter,
        "submitted_at" => now
      })

    {:accept, window, attempt}
  end

  @doc """
  Apply a verdict for the pending submission. `submission` is `%{"attempt" => n}`.
  Returns `{:resolved, window}` (credits `resolved_by`), `{:undetermined, window}`
  (clears pending, keeps the window open) or `:noop` (stale or unknown attempt).
  """
  def apply_verdict(window, verdict, submission, reason, now) do
    pending = window["pending"]

    cond do
      is_nil(pending) or not submission_matches?(pending, submission) ->
        :noop

      verdict == :resolved ->
        resolved_by = Map.take(pending, ["attempt", "url", "submitter", "submitted_at"])
        {:resolved, window |> Map.put("pending", nil) |> Map.put("resolved_by", resolved_by)}

      verdict == :undetermined ->
        last = %{
          "attempt" => pending["attempt"],
          "url" => pending["url"],
          "reason" => reason,
          "at" => now
        }

        {:undetermined, window |> Map.put("pending", nil) |> Map.put("last_undetermined", last)}

      true ->
        :noop
    end
  end

  @doc """
  At the deadline: `{:defer, window, deferrals, new_deadline}` while an attempt is in
  flight (bounded), else `{:fire, window, pending?}` (refund).
  """
  def deadline_plan(window, now, cfg) do
    cfg = config(cfg)
    deferrals = window["deadline_deferrals"] || 0

    if window["pending"] != nil and deferrals < cfg.max_deferrals do
      new_deadline = now + cfg.deadline_grace_sec

      {:defer,
       window
       |> Map.put("deadline_deferrals", deferrals + 1)
       |> Map.put("deadline_at", new_deadline), deferrals + 1, new_deadline}
    else
      {:fire, Map.put(window, "deadline_fired", true), window["pending"] != nil}
    end
  end

  def attempt_limit?(window, submitter, cfg) do
    count = get_in(window, ["attempts_by_submitter", submitter_key(submitter), "count"]) || 0
    count >= config(cfg).max_attempts
  end

  def cooldown?(window, submitter, now, cfg) do
    last_at = get_in(window, ["attempts_by_submitter", submitter_key(submitter), "last_at"])
    is_integer(last_at) and now - last_at < config(cfg).cooldown_sec
  end

  @doc "https, no userinfo, default port, host on (or under) an accepted domain."
  def accepted_url?(url, domains) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host, userinfo: nil, port: port}
      when is_binary(host) and host != "" and port in [nil, 443] ->
        IntelligentOracle.host_allowed?(url, domains)

      _ ->
        false
    end
  rescue
    _ -> false
  end

  def accepted_url?(_url, _domains), do: false

  def submission_matches?(pending, submission) when is_map(submission) do
    pending["attempt"] == (submission["attempt"] || submission[:attempt])
  end

  def submission_matches?(_pending, _submission), do: false

  defp submitter_key(nil), do: "anonymous"
  defp submitter_key(s), do: to_string(s)
end
