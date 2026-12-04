# Changelog

## 0.1.0 — unreleased

First cut, generalised from a private production keeper.

- `Router` / `Shard` objects: stable sharding, owner trust, at-least-once `oracle_ready` /
  `freeze` / `resolve` deliveries with capped backoff, persisted freeze barrier.
- Strategies as plugins: `EndDate` (kind `web`) and `NextEvent` (kind `tweet_proxy`,
  anchor → next original post → evidence-proxy snapshot, sentinel at the deadline).
- Evidence window (date + 7 d, 3 attempts per submitter, 5 min cooldown, bounded
  deadline deferral).
- Admin void lane (announce → delay → execute, cancellable; only for oracles created
  with `allow_admin_void`, only from `operator_sources`).
- `SourceCheck` preflight object and library: claim-aware, verdict cache, advisory.
- `Health` object with debounced alerts through `Notify` sinks.
- `Client.GenLayer` (live) and `Client.Mock` (refused in prod); `Store` behaviour,
  conformance suite and reference SQL; URL/SSRF gate; configurable deny-list (empty by
  default).
- `mix genswarms.oracle.deploy_factory` (S17).
- Refund expiry: after an off-chain `refund`, the keeper sends `expire()` once the
  oracle's `resolution_date + refund_after_seconds` has passed (idempotent action key
  `expire_oracle:<identity>`), so the oracle ends `Void` on chain instead of staying
  `Active`. An already-final oracle counts as done. Acked refunds wait in the new live
  state `expiring`. No refund window → `expire_unavailable` notify event. New events:
  `expire_scheduled`, `expire_unavailable`, `oracle_expired`, `expire_failed`.
