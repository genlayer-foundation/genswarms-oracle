defmodule Genswarms.Oracle.Strategy do
  @moduledoc """
  Resolution strategies (S9) as plugins. A strategy owns oracle-kind semantics; the
  shard owns scheduling, transactions, persistence and delivery.

  `waiting_resolution/3` runs when the job is due in `waiting_resolution` and returns:

    * `{:schedule, at_ms}` — check again at `at_ms`
    * `{:evidence_ready, evidence_url, evidence}` — resolve on chain with this URL
    * `{:refund, reason, evidence}` — settle off chain as a refund (no oracle attempt)
    * `{:start_grace, reason}` — source unavailable past the deadline: start the grace clock
    * `{:error, reason}` — retry with backoff

  `on_undetermined/3` decides what an UNDETERMINED (or `Error`) attempt means:
  `:open_window` or `{:refund, reason}`.

  `ctx` carries `spec_mod`, `readers`, `evidence_proxy`, `poll_interval_ms`,
  `grace_sec`, `store_mod`, `evidence_window` (config) and `now_ms`.
  """

  @callback waiting_resolution(job :: map(), ctx :: map(), now_ms :: integer()) :: term()
  @callback on_undetermined(job :: map(), ctx :: map(), now_ms :: integer()) ::
              :open_window | {:refund, String.t()}
  @doc "Whether the oracle needs an anchor (`set_anchor`) before it goes ready."
  @callback needs_anchor?(job :: map()) :: boolean()

  def deadline_ms(spec_mod, spec) do
    case spec_mod.deadline(spec) do
      {:ok, s} -> {:ok, s * 1000}
      e -> e
    end
  end

  def deadline_passed?(spec_mod, spec, now_ms) do
    case deadline_ms(spec_mod, spec) do
      {:ok, d} -> now_ms >= d
      _ -> true
    end
  end
end
