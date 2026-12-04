defmodule Genswarms.Oracle.Store do
  @moduledoc """
  The durable seam for the oracle objects. **The host owns the schema** (reference:
  `priv/reference_schema.sql`) and implements this behaviour over its own database;
  prove an implementation with `Genswarms.Oracle.StoreConformance.run!/1`.

  Three record kinds:

    * **jobs** — one row per oracle the keeper drives: `id` (string), `state`, `data`
      (a JSON-encodable map, see `Genswarms.Oracle.Job.to_data/1`).
    * **actions** — the action ledger (`Genswarms.Oracle.ActionRunner`), keyed by
      `action_key`; holds `status` and the encoded `result` (incl. GenLayer tx ids).
    * **source verdicts** — the SourceCheck cache (A14), keyed by a `(url, claim)`
      fingerprint, with `verified_at` (unix seconds) for the TTL.

  Semantics the objects rely on (the conformance suite checks each):

    * `save_job/3` and `save_action/7` are upserts and return `:ok` only once durable.
      The shard refuses to expose a barrier (freeze request) unless `save_job/3`
      returned exactly `:ok`.
    * `load_jobs(states)` returns only rows in `states` (all rows for `:all`).
    * Lookups are exact: a miss returns `nil`.
    * `source_verdict(key, ttl_s, now_s)` returns `nil` when the row is older than
      `ttl_s` at `now_s`.
  """

  @type job_row :: %{id: String.t(), state: String.t(), data: map()}
  @type action_row :: %{
          action_key: String.t(),
          oracle_id: String.t(),
          kind: String.t(),
          status: String.t(),
          request: map() | nil,
          result: map() | nil,
          last_error: String.t() | nil
        }

  @callback save_job(id :: String.t(), state :: String.t(), data :: map()) ::
              :ok | {:error, term()}
  @callback load_job(id :: String.t()) :: job_row() | nil
  @callback load_jobs(states :: [String.t()] | :all) :: [job_row()]

  @callback save_action(
              action_key :: String.t(),
              oracle_id :: String.t(),
              kind :: String.t(),
              status :: String.t(),
              request :: map() | nil,
              result :: map() | nil,
              last_error :: String.t() | nil
            ) :: :ok | {:error, term()}
  @callback load_action(action_key :: String.t()) :: action_row() | nil

  @callback source_verdict(cache_key :: String.t(), ttl_s :: pos_integer(), now_s :: integer()) ::
              map() | nil
  @callback save_source_verdict(
              cache_key :: String.t(),
              result :: map(),
              verified_at :: integer()
            ) ::
              :ok | {:error, term()}
end
