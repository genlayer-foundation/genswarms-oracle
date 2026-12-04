defmodule Genswarms.Oracle do
  @moduledoc """
  Oracle keeper objects for genswarms swarms: create and resolve Intelligent Oracle v2
  contracts on GenLayer, idempotently, from a swarm.

  | Module | Role |
  |---|---|
  | `Genswarms.Oracle.Router` | public object: shard routing, trust, owner delivery |
  | `Genswarms.Oracle.Shard` | keeper worker: transactions, strategies, evidence window, void lane |
  | `Genswarms.Oracle.SourceCheck` | claim-aware source preflight with a verdict cache (object + library) |
  | `Genswarms.Oracle.Health` | stall / client checks, debounced alerts to sinks |
  | `Genswarms.Oracle.Client` | GenLayer transport behaviour (`Client.GenLayer`, `Client.Mock`) |
  | `Genswarms.Oracle.IntelligentOracle` | every IO v2 ABI assumption, in one place |
  | `Genswarms.Oracle.Spec` | host seam: draft → oracle (`Spec.Neutral` default) |
  | `Genswarms.Oracle.Strategy` | `EndDate`, `NextEvent` |
  | `Genswarms.Oracle.EvidenceWindow` | evidence-window rules (pure) |
  | `Genswarms.Oracle.EvidenceReader` | reader behaviour (`Sorsa`, `Static`) |
  | `Genswarms.Oracle.EvidenceProxy` | client for the immutable snapshot proxy |
  | `Genswarms.Oracle.Store` | durable seam (`Store.Memory`, conformance, reference SQL) |
  | `Genswarms.Oracle.Notify` | notification-sink behaviour (`Logger`, `Object`, `Fun`) |
  | `Genswarms.Oracle.UrlGate`, `SourceBlocklist` | SSRF gate, deny-list |
  | `Genswarms.Oracle.Harness` | in-process object host for tests and dev |
  """

  def version, do: unquote(Mix.Project.config()[:version])
end
