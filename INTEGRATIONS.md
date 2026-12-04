# INTEGRATIONS — genswarms-oracle

A library of swarm objects: it opens no ports. Every connection is made with configuration
the host passes in; env var names below are the ones the reference runner reads (this
package itself reads env only in the `deploy_factory` mix task and the live tests).

## Outbound

| # | To | Transport | Auth | Endpoint | Cadence | Degrades to | Code |
|---|---|---|---|---|---|---|---|
| 1 | GenLayer chain RPC (writes, tx status) | HTTPS JSON-RPC via genswarms-evm / genswarms-genlayer (`addTransaction` through the EVM signer; `eth_call` status) | signer key (`ORACLE_SIGNER`, `ORACLE_KMS_KEY_ID` / `ORACLE_KMS_REGION`, dev-only `ORACLE_PRIVATE_KEY`) | network profile (`:bradbury`, `:clarke`) or `GENLAYER_CHAIN_RPC` | per due job step; polls every `poll_interval_ms` (5 s) while a tx is pending | retry with backoff; job stays in its state | `lib/genswarms/oracle/client/genlayer.ex:82`, `lib/genswarms/oracle/client/genlayer.ex:110` |
| 2 | GenLayer node RPC (`gen_call` reads: registry, `get_dict`, SourceCheck verdicts) | HTTPS JSON-RPC | none | `network.genlayer_rpc` / `GENLAYER_NODE_RPC` | per step / preflight | `{:error, _}` → retry; oracle treated as still deploying during prepare | `lib/genswarms/oracle/client/genlayer.ex:127` |
| 3 | IO v2 factory + oracle contracts | via 1 and 2 | owner = signer address | `factory` config (`ORACLE_FACTORY`) | create once per oracle; resolve per attempt; void lane on operator request; `expire()` once per refunded oracle after `resolution_date + refund_after_seconds` (open to anyone; skipped if already final) | see 1; no refund window → `expire_unavailable` notify event | `lib/genswarms/oracle/shard.ex:670`, `lib/genswarms/oracle/shard.ex:706`, `lib/genswarms/oracle/shard.ex:842` |
| 4 | SourceCheck contract (`check`, `get_verdict`, `get_check_count`) | via 1 and 2 | signer | `contract` config (`SOURCE_CHECK_CONTRACT`) | per preflight request, only on a cache and on-chain-verdict miss; poll 15 s → 60 s within 300 s | `pending` / `verification_incomplete` (advisory) | `lib/genswarms/oracle/source_check.ex:411` |
| 5 | Sorsa API (X timelines) | HTTPS POST `{base}/v3/user-tweets` via `curl` (headers in a 0600 `-K` file) | header `ApiKey` (`SORSA_API_KEY`) | `SORSA_BASE_URL`, default `https://api.sorsa.io` | every `poll_interval_ms` per waiting `tweet_proxy` oracle; ≤ 5 pages | `{:unavailable, _}` → retry; past the deadline, grace then refund | `lib/genswarms/oracle/evidence_reader/sorsa.ex:49`, `lib/genswarms/oracle/http.ex:53` |
| 6 | Evidence proxy (write) | HTTPS `PUT {base}/e/{key}` JSON via `curl` | `Authorization: Bearer` (`EVIDENCE_PROXY_WRITE_TOKEN`) | `EVIDENCE_PROXY_URL` | once per settling post | 409 = already stored (resolve anyway); 5xx → retry | `lib/genswarms/oracle/evidence_proxy.ex:39` |
| 7 | System DNS | `:inet.getaddrs` | none | — | per URL gate call | rejection | `lib/genswarms/oracle/url_gate.ex:57` |
| 8 | Owner / finder / notify objects | `Genswarms.Objects.ObjectServer.deliver_message/4` | swarm topology; router trusts `owner`, `evidence_sources`, `operator_sources` | in-swarm | per event | delivery failures logged; at-least-once resends for `oracle_ready` / `freeze` / `resolve` | `lib/genswarms/oracle/deliver.ex:13` |

## Inbound

Swarm messages only (see README "Owner protocol"). No network listeners.

## Storage

Host-supplied `Genswarms.Oracle.Store` (reference schema `priv/reference_schema.sql`:
`oracle_jobs`, `oracle_actions`, `oracle_source_verdicts`) and the
`Genswarms.Evm.Store` signer ledger.

## Environment variables

Read directly only by `mix genswarms.oracle.deploy_factory` and `test/…/live_test.exs`:

| Name | Use |
|---|---|
| `ORACLE_SIGNER`, `ORACLE_PRIVATE_KEY` | deploy task signer (throwaway testnet key) |
| `GENLAYER_CHAIN_RPC`, `GENLAYER_NODE_RPC`, `GENLAYER_NETWORK` | network overrides |
| `ORACLE_FACTORY`, `SOURCE_CHECK_CONTRACT` | live read-only tests |

## Build-time sources

`mix deps.get` fetches `genlayer-foundation/genswarms-genlayer` and
`genlayer-foundation/genswarms-evm` from GitHub, unless a sibling checkout exists or
`GENSWARMS_GENLAYER_PATH` / `GENSWARMS_EVM_PATH` point at local copies (`mix.exs:56`).
