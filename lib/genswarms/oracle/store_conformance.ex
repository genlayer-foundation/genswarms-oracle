defmodule Genswarms.Oracle.StoreConformance do
  @moduledoc """
  Executable conformance suite for a host's `Genswarms.Oracle.Store`. Run it against the
  real adapter on a throwaway database as part of the host's own gates:

      Genswarms.Oracle.StoreConformance.run!(MyApp.OracleStore)

  Raises on the first violation; returns `:ok`. Rows are minted under unique ids, so a
  dirty database does not confuse it, but it writes: never point it at production.
  Every lookup probes the miss next to the hit.
  """

  def run!(store) do
    u = System.unique_integer([:positive])
    id = "conf-#{u}"
    other = "conf-#{u}-other"

    data = %{
      "spec" => %{"id" => id, "outcomes" => ["Yes", "No"]},
      "attempt" => 3,
      "big" => 340_282_366_920_938_463_463_374_607_431_768_211_455,
      "nested" => %{"list" => [1, "two", nil, true]}
    }

    check!("save_job returns :ok", store.save_job(id, "preparing", data) == :ok)
    row = store.load_job(id)
    check!("load_job hit", match?(%{id: ^id, state: "preparing"}, row))
    check!("load_job round-trips data (incl. ints above 2^64)", row.data == data)
    check!("load_job miss", store.load_job(other) == nil)

    check!(
      "save_job upsert :ok",
      store.save_job(id, "polling", Map.put(data, "attempt", 4)) == :ok
    )

    row = store.load_job(id)
    check!("upsert replaces state and data", row.state == "polling" and row.data["attempt"] == 4)

    check!("second job :ok", store.save_job(other, "resolved", %{}) == :ok)
    polling = store.load_jobs(["polling"]) |> Enum.map(& &1.id)
    check!("load_jobs filters by state", id in polling and other not in polling)
    all = store.load_jobs(:all) |> Enum.map(& &1.id)
    check!("load_jobs :all returns every row", id in all and other in all)

    key = "#{id}:resolve_oracle"
    req = %{"oracle_id" => id, "state" => "resolving"}

    check!(
      "save_action started :ok",
      store.save_action(key, id, "resolve_oracle", "started", req, nil, nil) == :ok
    )

    a = store.load_action(key)
    check!("load_action hit", match?(%{action_key: ^key, status: "started", result: nil}, a))
    check!("load_action keeps request", a.request == req)
    check!("load_action miss", store.load_action(key <> ":missing") == nil)

    result = %{"shape" => "ok", "value" => %{"tx_id" => "0x" <> String.duplicate("ab", 32)}}

    check!(
      "save_action completed upsert :ok",
      store.save_action(key, id, "resolve_oracle", "completed", req, result, nil) == :ok
    )

    a = store.load_action(key)
    check!("completed action keeps result", a.status == "completed" and a.result == result)

    check!(
      "save_action error keeps last_error",
      store.save_action(key <> ":e", id, "x", "error", nil, nil, "boom") == :ok and
        store.load_action(key <> ":e").last_error == "boom"
    )

    vkey = "url:https://example.com/#{u}:claimfp"
    verdict = %{"status" => "usable", "why" => "ok", "found" => true}
    check!("save_source_verdict :ok", store.save_source_verdict(vkey, verdict, 1_000) == :ok)
    check!("source_verdict fresh hit", store.source_verdict(vkey, 100, 1_050) == verdict)
    check!("source_verdict expired is nil", store.source_verdict(vkey, 100, 1_101) == nil)
    check!("source_verdict miss", store.source_verdict(vkey <> "x", 100, 1_050) == nil)

    check!(
      "save_source_verdict upsert refreshes verified_at",
      store.save_source_verdict(vkey, verdict, 2_000) == :ok and
        store.source_verdict(vkey, 100, 2_050) == verdict
    )

    :ok
  end

  defp check!(label, true), do: label
  defp check!(label, _), do: raise("Oracle store conformance failed: #{label}")
end
