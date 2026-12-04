defmodule Genswarms.Oracle.ExpireTest do
  # A refund settles off chain; the keeper then sends expire() once the oracle's refund
  # window has passed, so the oracle does not stay Active on chain.
  use ExUnit.Case, async: false

  alias Genswarms.Oracle.{Client, Store}
  alias Genswarms.Oracle.Test.{Clock, Swarm}

  @window 3_600

  defp start(opts \\ []) do
    {:ok, events} = Agent.start_link(fn -> [] end)
    sink = fn e, l, p -> Agent.update(events, &[{e, l, p} | &1]) end
    s = Swarm.start(Keyword.merge([notify: sink], opts))
    Map.put(s, :events, events)
  end

  defp events(s, name),
    do: s.events |> Agent.get(&Enum.reverse/1) |> Enum.filter(&(elem(&1, 0) == name))

  defp expire_calls(s),
    do: Enum.filter(Client.Mock.calls(s.mock), fn {m, _, _} -> m == "expire" end)

  # Fixed-URL oracle (no evidence window): an UNDETERMINED verdict is a refund.
  defp refund(s, id, extra, ack? \\ true) do
    t0 = Clock.now(s.clock)

    spec =
      Swarm.web_spec(
        id,
        t0 + 60,
        Map.merge(%{"sources" => %{"urls" => ["https://example.org/results"]}}, extra)
      )

    Swarm.send_owner(s, %{action: "create", oracle_id: id, spec: spec})
    Swarm.tick(s)
    Swarm.tick(s)
    ready = Swarm.last(s, "oracle_ready")
    assert ready
    if ack?, do: Swarm.send_owner(s, %{action: "ready_ack", oracle_id: id})
    Clock.advance(s.clock, 120)
    Swarm.tick(s)

    if freeze = Swarm.last(s, "freeze") do
      Swarm.send_owner(s, %{action: "freeze_ack", oracle_id: id, nonce: freeze["nonce"]})
    end

    Swarm.tick(s)
    Swarm.tick(s)
    assert %{"result" => "refund"} = Swarm.last(s, "resolve")
    %{address: ready["oracle_address"], deadline: t0 + 60}
  end

  test "expire() is sent once the refund window has passed" do
    s = start()
    %{address: addr, deadline: deadline} = refund(s, "x-1", %{"refund_after_seconds" => @window})

    assert [{:expire_scheduled, :info, %{expire_at: at}}] = events(s, :expire_scheduled)
    assert at == deadline + @window

    # The owner acks the refund; the job stays live until the oracle is expired.
    Swarm.send_owner(s, %{action: "resolution_ack", oracle_id: "x-1"})

    assert %{state: "expiring", data: %{"expire" => %{"state" => "scheduled"}}} =
             Store.Memory.load_job("x-1")

    # Not before the window.
    Swarm.tick(s, 60)
    assert expire_calls(s) == []
    assert %{dict: %{"status" => "Active"}} = Client.Mock.oracle(s.mock, addr)

    Clock.set(s.clock, at)
    Swarm.tick(s, 0)
    assert [{"expire", _, []}] = expire_calls(s)
    Swarm.tick(s)

    assert %{dict: %{"status" => "Void", "void_kind" => "expired"}} =
             Client.Mock.oracle(s.mock, addr)

    assert [{:oracle_expired, :info, %{oracle_status: "Void"}}] = events(s, :oracle_expired)

    assert %{state: "resolved", data: %{"expire" => %{"state" => "done"}}} =
             Store.Memory.load_job("x-1")

    # Idempotent action key, recorded in the ledger.
    assert %{status: "completed"} = Store.Memory.load_action("x-1:expire_oracle")

    # Done: no further expire.
    Swarm.tick(s, 3_600)
    assert length(expire_calls(s)) == 1
  end

  test "an oracle someone else already expired counts as done, with no tx" do
    s = start()
    %{address: addr} = refund(s, "x-2", %{"refund_after_seconds" => @window})
    Swarm.send_owner(s, %{action: "resolution_ack", oracle_id: "x-2"})

    Clock.advance(s.clock, @window)

    {:ok, _} =
      Client.Mock.external_write(s.mock, "0x" <> String.duplicate("77", 20), addr, "expire", [])

    Swarm.tick(s)

    assert [{"expire", _, []}] = expire_calls(s)
    assert [{:oracle_expired, :info, %{oracle_status: "Void"}}] = events(s, :oracle_expired)
    assert %{state: "resolved"} = Store.Memory.load_job("x-2")
  end

  test "an expire that reverts because the oracle became final is still success" do
    s = start()
    %{address: addr} = refund(s, "x-3", %{"refund_after_seconds" => @window})
    Swarm.send_owner(s, %{action: "resolution_ack", oracle_id: "x-3"})
    Clock.advance(s.clock, @window)

    # The chain's clock lags the keeper's: the keeper's expire() reverts.
    Client.Mock.set_now(s.mock, Clock.now(s.clock) - 3_000)
    Swarm.tick(s, 0)
    assert [{"expire", _, []}] = expire_calls(s)
    assert %{dict: %{"status" => "Active"}} = Client.Mock.oracle(s.mock, addr)

    # Before the keeper polls its tx, a third party expires the oracle.
    Client.Mock.set_now(s.mock, nil)

    {:ok, _} =
      Client.Mock.external_write(s.mock, "0x" <> String.duplicate("77", 20), addr, "expire", [])

    Swarm.tick(s)

    assert [{:oracle_expired, :info, %{oracle_status: "Void"}}] = events(s, :oracle_expired)
    assert events(s, :expire_failed) == []

    assert %{state: "resolved", data: %{"expire" => %{"state" => "done"}}} =
             Store.Memory.load_job("x-3")

    assert length(expire_calls(s)) == 2
  end

  test "a reverted expire is retried under a new tx key" do
    s = start()
    %{address: addr} = refund(s, "x-8", %{"refund_after_seconds" => @window})
    Swarm.send_owner(s, %{action: "resolution_ack", oracle_id: "x-8"})
    Clock.advance(s.clock, @window)

    Client.Mock.set_now(s.mock, Clock.now(s.clock) - 3_000)
    Swarm.tick(s, 0)
    Swarm.tick(s)
    assert [{:tx_failed, :warning, %{kind: "expire_oracle"}}] = events(s, :tx_failed)

    Client.Mock.set_now(s.mock, nil)
    Swarm.tick(s)
    Swarm.tick(s)

    assert %{dict: %{"status" => "Void", "void_kind" => "expired"}} =
             Client.Mock.oracle(s.mock, addr)

    assert %{status: "completed"} = Store.Memory.load_action("x-8:expire_oracle:tx:1")
    assert %{state: "resolved"} = Store.Memory.load_job("x-8")
  end

  test "no refund window: notify instead of expiring" do
    s = start()
    %{address: addr} = refund(s, "x-4", %{})

    assert [{:expire_unavailable, :warning, %{oracle_id: "x-4", reason: reason}}] =
             events(s, :expire_unavailable)

    assert reason =~ "refund_after_seconds = 0"
    Swarm.send_owner(s, %{action: "resolution_ack", oracle_id: "x-4"})
    assert %{state: "resolved"} = Store.Memory.load_job("x-4")
    Swarm.tick(s, 30 * 24 * 3_600)
    assert expire_calls(s) == []
    assert %{dict: %{"status" => "Active"}} = Client.Mock.oracle(s.mock, addr)
  end

  test "a resolved or voided oracle schedules no expire" do
    s = start()
    t0 = Clock.now(s.clock)
    spec = Swarm.web_spec("x-5", t0 + 60, %{"refund_after_seconds" => @window})
    Client.Mock.push_verdict(s.mock, "x-5", "Yes")
    Swarm.send_owner(s, %{action: "create", oracle_id: "x-5", spec: spec})
    Swarm.tick(s)
    Swarm.tick(s)
    Swarm.send_owner(s, %{action: "ready_ack", oracle_id: "x-5"})
    Clock.advance(s.clock, 120)
    Swarm.tick(s)
    freeze = Swarm.last(s, "freeze")
    Swarm.send_owner(s, %{action: "freeze_ack", oracle_id: "x-5", nonce: freeze["nonce"]})
    Swarm.tick(s)
    Swarm.tick(s)
    assert %{"result" => "resolved"} = Swarm.last(s, "resolve")
    assert events(s, :expire_scheduled) == []
    assert events(s, :expire_unavailable) == []
  end

  test "without owner acks the job goes straight to expiring" do
    s = start(shard: [owner_acks: false])
    %{address: addr} = refund(s, "x-6", %{"refund_after_seconds" => @window}, false)
    assert %{state: "expiring"} = Store.Memory.load_job("x-6")

    Clock.advance(s.clock, @window)
    Swarm.tick(s, 0)
    Swarm.tick(s)
    assert %{dict: %{"status" => "Void"}} = Client.Mock.oracle(s.mock, addr)
    assert %{state: "resolved"} = Store.Memory.load_job("x-6")
  end

  test "an expiring job survives a shard restart" do
    s = start()
    refund(s, "x-7", %{"refund_after_seconds" => @window})
    Swarm.send_owner(s, %{action: "resolution_ack", oracle_id: "x-7"})

    shard = Genswarms.Oracle.Shard.owner_shard("x-7", 2)

    {:ok, st} =
      Genswarms.Oracle.Shard.init(%{
        shard: shard,
        shard_count: 2,
        store_mod: Store.Memory,
        client_mod: Client.Mock,
        client_ctx: s.mock,
        auto_tick: false
      })

    assert %{state: "expiring", expire: %{"state" => "scheduled"}} = st.jobs["x-7"]
  end
end
