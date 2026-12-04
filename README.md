# genswarms-oracle

Oracle keeper objects for [genswarms](https://github.com/genlayerlabs/genswarms) swarms.
They create and resolve **Intelligent Oracle v2** contracts on GenLayer, idempotently,
on behalf of an **owner** object in your swarm (a market, an escrow, a bounty board).

The keeper does the chain work. Your owner object decides what an outcome means: payouts,
refunds, notifications.

```
owner ──create / acks / evidence──▶ oracle_router ──▶ oracle_shard_N ──▶ GenLayer
  ▲                                     │               (IO v2 factory, oracles)
  └──oracle_ready / freeze / resolve────┘
owner ──check_sources──▶ oracle_source_check ──▶ SourceCheck contract
oracle_health ──alerts──▶ Notify sinks
```

The reference app is
[genswarms-oracle-runner](https://github.com/genlayer-foundation/genswarms-oracle-runner). It adds Postgres stores, an
evidence proxy, a headless intake API and an MCP server.

## Install

```elixir
{:genswarms_oracle, github: "genlayer-foundation/genswarms-oracle"}
```

`genswarms` is a peer dependency (the objects call
`Genswarms.Objects.ObjectServer.deliver_message/4` at runtime). The package depends on
`genswarms_genlayer` and `genswarms_evm`.

## Objects

### `Genswarms.Oracle.Router` (`oracle_router`)

This is the public object. It does no chain work. It assigns ids to shards with
`:erlang.phash2(id, shard_count)`; a persisted job keeps its shard. It forwards results
to the owner only when they come from the shard that owns the id.

| Config | Default | |
|---|---|---|
| `owner` | required | the only sender of `create`, `*_ack` and `tick` |
| `shard_count` | 4 | |
| `evidence_sources` | `[owner]` | may send `submit_evidence` |
| `operator_sources` | `[]` | may send `operator_void` / `operator_cancel_void` |
| `finder` | `nil` | receives `find_evidence` when a window opens |
| `store_mod` | `Store.Memory` | |

### `Genswarms.Oracle.Shard` (`oracle_shard_<n>`)

| Config | Default | |
|---|---|---|
| `shard`, `shard_count` | required | |
| `client_mod`, `client_ctx` | required | `Client.GenLayer` or `Client.Mock` |
| `factory` | required in prod | IO v2 factory address |
| `store_mod` | `Store.Memory` | refused in prod unless `allow_ephemeral: true` |
| `mode` | `:dev` | `:prod` refuses the mock client, the memory store and a missing factory |
| `spec_mod`, `spec_opts` | `Spec.Neutral`, `[]` | the host seam: draft → oracle |
| `freeze` | `:required` | `:skip` resolves without a freeze handshake |
| `owner_acks` | `true` | `false`: deliveries are sent once, with no resend |
| `evidence_window` | defaults below | map, or `false` to disable |
| `readers` | `%{}` | `%{"tweet_proxy" => {EvidenceReader.Sorsa, api_key: …}}` |
| `evidence_proxy` | `nil` | `%{url:, write_token:}` (required for `tweet_proxy`) |
| `source_blocklist` / `source_blocklist_path` | none | deny-list; **empty by default** |
| `notify` | Logger | sink(s), `false` for none |
| `poll_interval_ms` | 5 000 | tx / reader polling |
| `min_backoff_ms`, `max_backoff_ms` | 1 000, 300 000 | retries and resends |
| `max_tx_tries` | 6 | reverted txs before giving up (a resolve then counts as UNDETERMINED) |
| `grace_sec` | 21 600 | reader outage after the deadline, before a refund |
| `max_concurrency` | 64 | steps in flight per shard |

### `Genswarms.Oracle.SourceCheck` (`oracle_source_check`)

This is a source preflight against the shared SourceCheck contract.

- It is claim-aware: each source is judged against the oracle's title, description and rules.
- A domain is checked at its homepage.
- Results are cached in the `Store` for `ttl_s` (7 d).
- A fresh on-chain verdict for the same (url, claim) is reused without a new transaction.
- The result is **advisory**: `sources_look_good` | `sources_may_not_work` | `verification_incomplete`.

It can also be used as a library: `SourceCheck.verify/2` (blocking) or
`SourceCheck.cached/2` (no chain calls).

### `Genswarms.Oracle.Health` (`oracle_health`)

It checks client health, jobs stalled past their date, stuck creates and unacked
deliveries. Alerts are debounced and sent as `:health_down` / `:health_up` to the
`notify` sinks.

## Owner protocol

All messages are JSON with an `action`.

**Owner → router**

| action | fields |
|---|---|
| `create` | `oracle_id`, `spec` (see `Spec.Neutral`), `commitment?`, `meta?` |
| `ready_ack` | `oracle_id` |
| `freeze_ack` | `oracle_id`, `nonce` (echo from `freeze`) |
| `resolution_ack` | `oracle_id` |
| `submit_evidence` | `oracle_id`, `evidence_url`, `submitter` |
| `status` | `oracle_id` (synchronous reply) |
| `tick` | `oracle_id?` (advance due work now) |
| `operator_void` / `operator_cancel_void` | `oracle_id`, `reason` (operators only) |

**Router → owner**

| action | meaning | delivery |
|---|---|---|
| `oracle_ready` | `oracle_address`, `kind`, `meta` (create tx, anchor) | resent until `ready_ack` |
| `freeze` | evidence is known; stop trading, then ack with `nonce` | resent until `freeze_ack` |
| `resolve` | `result`: `resolved` \| `refund` \| `void`; `outcome`, `outcome_index`, `outcome_code`, `reason`, `evidence`, `submission?`, `resolved_by?` | resent until `resolution_ack` |
| `create_rejected` | `errors: [{field, message}]` | once |
| `evidence_window` | `status`: `open` \| `undetermined` \| `closed`; `deadline_at`, `accepted_domains` | once |
| `evidence_result` | `accepted`, `code?`, `reason?`, `attempt?`, `submitter` | once |
| `void` | `status`: `announced` \| `cancelled` \| `executed` \| `superseded` \| `refused` \| `failed`; `executable_at?` | once |

Deliveries are **at least once**, so make your owner idempotent per `oracle_id`. A lost
message is never terminal; resends back off up to `max_backoff_ms`.

## Lifecycle

```
preparing → [anchoring] → waiting_ready_ack → waiting_resolution → waiting_freeze
  → resolving → polling → (evidence_window ⇄ waiting_freeze …) → awaiting_ack
  → [expiring] → resolved
                 failed
```

1. **Prepare.**
   - Before paying for a create, the keeper looks the oracle up in the factory registry
     (`get_oracle(i)`, newest first) by `(prediction_market_id, owner)`.
   - If it is not there, it sends `create_oracle(kind, params)`.
   - After the create is finalized, it reads the address back from the registry and
     checks `get_dict()` against the spec.
2. **Anchor** (`tweet_proxy` only). The reader's newest original post becomes `set_anchor(url)`.
3. **Wait.** The strategy decides when there is evidence.
   - `EndDate`: resolve at the date with the oracle's initial URL. For domain oracles that
     is the first domain's homepage; for fixed URLs it is `""`.
   - `NextEvent`:
     - It resolves on the first original post after the anchor, published before the deadline.
     - The post's text is first registered with the evidence proxy (`PUT /e/{key}`).
     - If no post arrives by the deadline, it resolves with the `no_event_sentinel`.
     - If the reader is down past the deadline, it waits `grace_sec`, then refunds.
4. **Freeze.** The keeper sends `freeze` and waits for `freeze_ack` (unless `freeze: :skip`).
   The barrier is persisted before the first freeze is sent.
5. **Resolve.**
   - The keeper sends `resolve_with_attempt(evidence_url, attempt_key)`, then reads
     `get_dict()` and trusts the stored status, not the leader's output.
   - `Error` is treated like UNDETERMINED: retryable, never terminal.
6. **Evidence window** (`EndDate` with domain sources only).
   - After UNDETERMINED, evidence URLs from `evidence_sources` are accepted until
     `resolution_date + window_sec`.
   - Each accepted URL is its own attempt, with its own attempt key.
   - If nothing settles the oracle by the deadline, the result is a refund.

Fixed-URL oracles get no window, so UNDETERMINED means a refund.

7. **Expire** (refunds only). A refund is settled off chain, so the oracle is still
   `Active` (outcome code 0) on chain.
   - If the oracle has a refund window (`refund_after_seconds > 0`), the keeper sends
     `expire()` once `resolution_date + refund_after_seconds` has passed. The oracle
     becomes `Void` (`void_kind` `expired`, outcome code 2¹²⁸ − 1).
   - Action key `expire_oracle:<identity>`; a reverted tx retries under `:tx:<n>` up to
     `max_tx_tries`, then `expire_failed`.
   - An oracle that is already `Void` or `Resolved` (expired by someone else, voided,
     resolved) counts as done; no tx is sent.
   - After the owner's `resolution_ack` the job stays live in `expiring` until then,
     so a restart keeps the obligation.
   - Without a refund window nothing can expire it: the keeper emits
     `expire_unavailable` (warning) to the notify sinks. Set `refund_after_seconds` in
     the spec if you want refunded oracles to end `Void` on chain.

### Evidence window defaults

| Key | Default |
|---|---|
| `window_sec` | 7 days |
| `max_attempts` | 3 per submitter |
| `cooldown_sec` | 300 |
| `deadline_grace_sec` | 600 (deferral while an attempt is in flight) |
| `max_deferrals` | 3 |

### Admin void

`operator_void` runs only when both of these hold:

- the oracle was created with `allow_admin_void: true`;
- the sender is in `operator_sources`.

The steps are:

1. `announce_void(reason)`.
2. Read `void_executable_at` and notify the owner.
3. At that time, `execute_void()`.

`operator_cancel_void` sends `cancel_void()` before execution. If a resolution lands
first, the void is reported as `superseded`.

## Idempotency

| Key | Format | Use |
|---|---|---|
| gateway key | `<action>:<identity>[:submission:<n>]` | on-chain `attempt_key`; EVM signer action key |
| tx key | gateway key + `:tx:<n>` after an on-chain failure | a reverted attempt leaves its `attempt_key` free; the retry needs a new EVM tx |
| runner key | `<identity>:<action>[…]` | the `Store` action ledger (completed actions replay) |

`identity` is `commitment` when given, otherwise `oracle_id`.

## Behaviours (host seams)

| Behaviour | Implementations |
|---|---|
| `Client` | `Client.GenLayer`, `Client.Mock` |
| `Store` | `Store.Memory`; conformance: `StoreConformance.run!/1`; schema: `priv/reference_schema.sql` |
| `Spec` | `Spec.Neutral` |
| `Strategy` | `Strategy.EndDate`, `Strategy.NextEvent` |
| `EvidenceReader` | `EvidenceReader.Sorsa`, `EvidenceReader.Static` |
| `Notify` | `Notify.Logger`, `Notify.Object`, `Notify.Fun` |

## Events (Notify)

`oracle_job_opened`, `oracle_create_rejected`, `oracle_prepared`, `tx_sent`,
`tx_failed`, `oracle_retry`, `oracle_failed`, `oracle_result`, `evidence_window_open`,
`evidence_accepted`, `evidence_deadline_deferred`, `delivery_unacked`,
`void_requested`, `void_refused`, `void_announced`, `void_cancelled`,
`void_executed`, `void_failed`, `expire_scheduled`, `expire_unavailable`,
`oracle_expired`, `expire_failed`, `health_down`, `health_up`.

Each event is `(event, level, payload)`. Every shard event carries `oracle_id` and `shard`.

## IO v2 ABI

Every contract assumption lives in `Genswarms.Oracle.IntelligentOracle`: method names,
kinds, params, the registry scan, `get_dict` interpretation and limits. The authority is
`intelligent-contracts/CONTRACT_API.md` in the IO v2 repo.

**Funding the child deploy:**

- `create_oracle` emits a child deploy message.
- On fee-policy networks, set `create_message_fees:` on `Client.GenLayer` to fund it.
  Without it a Bradbury `create_oracle` finishes with an error (`FINISHED_WITH_ERROR`).
  Verified on Bradbury 2026-12-04: a pool of `2000000000000008470` wei (the fee value of the
  deploy message's default parameters) funds it; see the module doc.
- Or fund it with an explicit allocation:
  `write_opts: %{"create_oracle" => [message_allocations: [...]]}` (see
  `Genswarms.GenLayer.MessageAllocation`); the pool is then not added.

## Deploying a factory

```
ORACLE_SIGNER=local ORACLE_PRIVATE_KEY=0x<throwaway testnet key> \
GENLAYER_NODE_RPC=https://… \
mix genswarms.oracle.deploy_factory --code-dir <io-v2>/intelligent-contracts/dist --dry-run
```

The task deploys the factory empty, then sends one `add_kind` transaction per kind. A
factory with every kind exceeds Bradbury's 131 072-hex-char calldata cap.

Use a throwaway key. Never use a production key or a foundation key.

## Development

```
mix test                 # offline; live read-only tests are excluded
mix test --only live     # ORACLE_FACTORY=… SOURCE_CHECK_CONTRACT=… GENLAYER_NODE_RPC=…
checks/run.sh            # brand gate + format + tests
```

`genswarms_genlayer` and `genswarms_evm` come from GitHub. To develop against local
checkouts, keep them next to this one (`../genswarms-genlayer`, `../genswarms-evm`) or set
`GENSWARMS_GENLAYER_PATH` / `GENSWARMS_EVM_PATH` to absolute paths.

`Genswarms.Oracle.Harness` hosts the objects in-process without a genswarms runtime. The
end-to-end tests use it with `Client.Mock`.

## License

MIT
