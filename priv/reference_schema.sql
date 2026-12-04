-- ============================================================================
-- Genswarms.Oracle — REFERENCE PostgreSQL schema for the Genswarms.Oracle.Store contract
-- ============================================================================
--
-- A reference, not a migration runner: the host owns its schema and migrations. Copy
-- these statements, then prove your adapter with
-- `Genswarms.Oracle.StoreConformance.run!(YourStore)` against a throwaway database.
-- The conformance suite, not this file, is the authority.
--
-- The EVM signer ledger (Genswarms.Evm.Store) is a separate table, `evm_txs`; see
-- genswarms-evm priv/reference_schema.sql. The two share action keys: the oracle
-- action row records the GenLayer tx id the signer's one addTransaction produced.
--
-- data / request / result are JSON. Integers above 2^53 (outcome codes are up to
-- 2^128 - 1) must survive the round trip: store JSONB and decode with a JSON library
-- that keeps big integers (Jason does), never through a float.

CREATE TABLE IF NOT EXISTS oracle_jobs (
  id          TEXT PRIMARY KEY,                -- the oracle id (prediction_market_id)
  state       TEXT NOT NULL,
  data        JSONB NOT NULL,
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Shards reload non-terminal jobs at boot; the health object scans by state.
CREATE INDEX IF NOT EXISTS oracle_jobs_state ON oracle_jobs (state);

CREATE TABLE IF NOT EXISTS oracle_actions (
  action_key  TEXT PRIMARY KEY,
  oracle_id   TEXT NOT NULL,
  kind        TEXT NOT NULL,                   -- prepare_oracle, resolve_oracle, ...
  status      TEXT NOT NULL,                   -- started | completed | error | transport_error | pending
  request     JSONB,
  result      JSONB,                           -- {"shape": "ok", "value": {"tx_id": ...}}
  last_error  TEXT,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS oracle_actions_oracle ON oracle_actions (oracle_id);

CREATE TABLE IF NOT EXISTS oracle_source_verdicts (
  cache_key    TEXT PRIMARY KEY,               -- "url:<canonical url>:<sha256(claim)>"
  result       JSONB NOT NULL,
  verified_at  BIGINT NOT NULL                 -- unix seconds; TTL is applied on read
);

-- save_job:
--   INSERT INTO oracle_jobs (id, state, data) VALUES ($1, $2, $3)
--   ON CONFLICT (id) DO UPDATE SET state = $2, data = $3, updated_at = now();
--
-- source_verdict(key, ttl_s, now_s):
--   SELECT result FROM oracle_source_verdicts
--    WHERE cache_key = $1 AND $3 - verified_at <= $2;
