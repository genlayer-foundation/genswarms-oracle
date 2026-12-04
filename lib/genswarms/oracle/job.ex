defmodule Genswarms.Oracle.Job do
  @moduledoc """
  One oracle the keeper drives: lifecycle states and the persisted shape.

  States (terminal in bold): `preparing` → `anchoring` (`tweet_proxy` only) →
  `waiting_ready_ack` → `waiting_resolution` → `waiting_freeze` → `resolving` →
  `polling` → (`evidence_window` ⇄ `waiting_freeze`/`resolving`/`polling`) →
  `awaiting_ack` → [`expiring`] → **`resolved`** | **`failed`**. `expiring`: a refund the
  owner has acked, while the keeper still owes the oracle an `expire()`.

  The state strings and the `to_data/1` keys are wire format: they are what a host's
  database holds across upgrades. Change them only with a migration.
  """

  @states [
    {"preparing", false},
    {"anchoring", false},
    {"waiting_ready_ack", false},
    {"waiting_resolution", false},
    {"waiting_freeze", false},
    {"resolving", false},
    {"polling", false},
    {"evidence_window", false},
    {"awaiting_ack", false},
    {"expiring", false},
    {"resolved", true},
    {"failed", true}
  ]

  @names Enum.map(@states, &elem(&1, 0))
  @terminal for {s, true} <- @states, do: s

  def states, do: @names
  def terminal_states, do: @terminal
  def live_states, do: @names -- @terminal
  def terminal?(state), do: state in @terminal

  def load_state!(state) when state in @names, do: state
  def load_state!(state), do: raise(ArgumentError, "unknown oracle job state #{inspect(state)}")

  @fields ~w(shard spec commitment owner_meta oracle_address meta anchor evidence_url evidence
             analysis result outcome outcome_index outcome_code reason freeze_nonce
             grace_started_at next_check_at attempt last_transition_at last_status last_error
             submission tx window void expire created_at)a

  def new(id, shard, spec, now_ms, extra \\ %{}) do
    base = Map.new(@fields, &{&1, nil})

    Map.merge(base, %{
      id: to_string(id),
      shard: shard,
      state: "preparing",
      spec: spec,
      meta: %{},
      evidence: %{},
      analysis: %{},
      attempt: 0,
      next_check_at: now_ms,
      last_transition_at: now_ms,
      created_at: now_ms
    })
    |> Map.merge(extra)
  end

  def to_data(job), do: Map.new(@fields, fn f -> {Atom.to_string(f), Map.get(job, f)} end)

  def from_data(id, state, data, shard, now_ms) do
    base =
      Map.new(@fields, fn f -> {f, Map.get(data, Atom.to_string(f))} end)

    Map.merge(base, %{
      id: to_string(id),
      state: load_state!(state),
      shard: data["shard"] || shard,
      meta: data["meta"] || %{},
      evidence: data["evidence"] || %{},
      analysis: data["analysis"] || %{},
      attempt: data["attempt"] || 0,
      next_check_at: data["next_check_at"] || now_ms,
      last_transition_at: data["last_transition_at"] || now_ms
    })
  end

  @doc "Public summary (MCP, status replies): no tx internals."
  def summary(job) do
    %{
      "id" => job.id,
      "state" => job.state,
      "oracle_address" => job.oracle_address,
      "result" => job.result,
      "outcome" => job.outcome,
      "outcome_index" => job.outcome_index,
      "outcome_code" => job.outcome_code,
      "reason" => job.reason,
      "evidence_url" => job.evidence_url,
      "last_status" => job.last_status,
      "last_error" => job.last_error,
      "window" =>
        job.window &&
          Map.take(job.window, [
            "deadline_at",
            "attempt_seq",
            "pending",
            "last_undetermined",
            "resolved_by"
          ]),
      "void" => job.void && Map.take(job.void, ["state", "reason", "executable_at"]),
      "expire" => job.expire && Map.take(job.expire, ["state", "at", "oracle_status"]),
      "spec" => job.spec
    }
  end
end
