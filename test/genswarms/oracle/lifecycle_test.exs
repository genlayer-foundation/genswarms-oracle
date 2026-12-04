defmodule Genswarms.Oracle.LifecycleTest do
  # End to end on Client.Mock: create → preflight → wait → resolve UNDETERMINED →
  # evidence window → resolve → owner ack.
  use ExUnit.Case, async: false

  alias Genswarms.Oracle.{Client, Store}
  alias Genswarms.Oracle.Test.{Clock, Swarm}

  setup do
    s = Swarm.start()
    {:ok, s: s, t0: Clock.now(s.clock)}
  end

  defp prepare_ready(s, spec) do
    Swarm.send_owner(s, %{action: "create", oracle_id: spec["id"], spec: spec})
    # create tx → registry lookup → get_dict
    Swarm.tick(s)
    Swarm.tick(s)
    ready = Swarm.last(s, "oracle_ready")
    assert ready, "expected oracle_ready, got #{inspect(Swarm.actions(s))}"
    ready
  end

  defp freeze_and_resolve(s) do
    freeze = Swarm.last(s, "freeze")
    assert freeze

    Swarm.send_owner(s, %{
      action: "freeze_ack",
      oracle_id: freeze["oracle_id"],
      nonce: freeze["nonce"]
    })

    # resolve tx, then poll + read outcome
    Swarm.tick(s)
    Swarm.tick(s)
  end

  test "full lifecycle with an evidence window", %{s: s, t0: t0} do
    spec = Swarm.web_spec("m-1", t0 + 3_600)

    # preflight (advisory, claim-aware)
    Swarm.send_owner(
      s,
      %{action: "check_sources", request_id: "r1", spec: spec},
      :oracle_source_check
    )

    pre = Swarm.await(s, "source_check_result")
    assert pre["confidence"] == "sources_look_good"

    assert [%{"type" => "domain", "status" => "usable", "url" => "https://example.org/"}] =
             pre["results"]

    ready = prepare_ready(s, spec)
    assert ready["oracle_id"] == "m-1"
    assert ready["kind"] == "web"
    addr = ready["oracle_address"]

    assert %{dict: %{"prediction_market_id" => "m-1", "owner" => owner}} =
             Client.Mock.oracle(s.mock, addr)

    assert owner == Client.Mock.address(s.mock)

    # at-least-once: unacked oracle_ready is re-sent
    Swarm.tick(s, 5)
    assert Enum.count(Swarm.inbox(s), &(&1["action"] == "oracle_ready")) >= 2

    Swarm.send_owner(s, %{action: "ready_ack", oracle_id: "m-1"})
    Swarm.tick(s)
    assert Swarm.last(s, "freeze") == nil

    # resolution date passes; default mock verdict is UNDETERMINED
    Clock.advance(s.clock, 3_600)
    Swarm.tick(s)

    assert %{"nonce" => "m-1:freeze", "evidence_url" => "https://example.org/"} =
             Swarm.last(s, "freeze")

    freeze_and_resolve(s)

    window = Swarm.last(s, "evidence_window")
    assert window["status"] == "open"
    assert window["accepted_domains"] == ["example.org"]
    assert window["deadline_at"] == t0 + 3_600 + 7 * 24 * 3_600

    # a wrong domain is refused, a right one accepted
    Swarm.send_owner(s, %{
      action: "submit_evidence",
      oracle_id: "m-1",
      evidence_url: "https://other.test/x",
      submitter: "u1"
    })

    assert %{"accepted" => false, "code" => "domain_not_accepted"} =
             Swarm.last(s, "evidence_result")

    Client.Mock.push_verdict(s.mock, "m-1", "Yes")
    Swarm.clear(s)

    Swarm.send_owner(s, %{
      action: "submit_evidence",
      oracle_id: "m-1",
      evidence_url: "https://news.example.org/final",
      submitter: "u1"
    })

    assert %{"accepted" => true, "attempt" => 1} = Swarm.last(s, "evidence_result")
    assert %{"nonce" => "m-1:freeze:submission:1"} = Swarm.last(s, "freeze")
    freeze_and_resolve(s)

    resolve = Swarm.last(s, "resolve")
    assert resolve["result"] == "resolved"
    assert resolve["outcome"] == "Yes"
    assert resolve["outcome_index"] == 0
    assert resolve["outcome_code"] == 1
    assert resolve["submission"]["attempt"] == 1
    assert resolve["resolved_by"]["submitter"] == "u1"

    # both attempts are on chain under their own attempt keys
    %{dict: d} = Client.Mock.oracle(s.mock, addr)

    assert Enum.map(d["attempts"], & &1["attempt_key"]) == [
             "resolve_oracle:m-1",
             "resolve_oracle:m-1:submission:1"
           ]

    assert d["status"] == "Resolved"

    # resend until acked, then terminal
    Swarm.tick(s, 5)
    assert Enum.count(Swarm.inbox(s), &(&1["action"] == "resolve")) >= 2
    Swarm.send_owner(s, %{action: "resolution_ack", oracle_id: "m-1"})
    assert %{state: "resolved"} = Store.Memory.load_job("m-1")

    n = length(Swarm.inbox(s))
    Swarm.tick(s, 60)
    assert length(Swarm.inbox(s)) == n
  end

  test "window closes without a settling source → refund", %{s: s, t0: t0} do
    spec = Swarm.web_spec("m-2", t0 + 60)
    prepare_ready(s, spec)
    Swarm.send_owner(s, %{action: "ready_ack", oracle_id: "m-2"})
    Clock.advance(s.clock, 120)
    Swarm.tick(s)
    freeze_and_resolve(s)
    assert %{"status" => "open"} = Swarm.last(s, "evidence_window")

    Clock.advance(s.clock, 8 * 24 * 3_600)
    Swarm.tick(s)
    void = Genswarms.Oracle.IntelligentOracle.void_code()
    assert %{"result" => "refund", "outcome_code" => ^void} = Swarm.last(s, "resolve")
    assert %{"status" => "closed"} = Swarm.last(s, "evidence_window")
  end

  test "fixed-URL oracle gets no window: UNDETERMINED is a refund", %{s: s, t0: t0} do
    spec =
      Swarm.web_spec("m-3", t0 + 60, %{"sources" => %{"urls" => ["https://example.org/results"]}})

    prepare_ready(s, spec)
    Swarm.send_owner(s, %{action: "ready_ack", oracle_id: "m-3"})
    Clock.advance(s.clock, 120)
    Swarm.tick(s)
    assert %{"evidence_url" => ""} = Swarm.last(s, "freeze")
    freeze_and_resolve(s)
    assert %{"result" => "refund"} = Swarm.last(s, "resolve")
    assert Swarm.last(s, "evidence_window") == nil
  end

  test "a reverted resolve retries under the same attempt key with a new tx key", %{s: s, t0: t0} do
    spec = Swarm.web_spec("m-4", t0 + 60)
    prepare_ready(s, spec)
    Swarm.send_owner(s, %{action: "ready_ack", oracle_id: "m-4"})
    Clock.advance(s.clock, 120)
    Swarm.tick(s)
    Client.Mock.push_verdict(s.mock, "m-4", {:revert, "[TRANSIENT] source unreachable"})
    Client.Mock.push_verdict(s.mock, "m-4", "No")
    freeze_and_resolve(s)
    # failed tx → backoff → resend
    Swarm.tick(s, 5)
    Swarm.tick(s, 5)

    assert %{"result" => "resolved", "outcome" => "No"} = Swarm.last(s, "resolve")
    keys = s.mock |> Client.Mock.txs() |> Map.values() |> Enum.map(& &1.key)
    assert "resolve_oracle:m-4" in keys
    assert "resolve_oracle:m-4:tx:1" in keys
    %{dict: d} = Client.Mock.oracle(s.mock, Swarm.last(s, "resolve")["oracle_address"])
    assert Enum.map(d["attempts"], & &1["attempt_key"]) == ["resolve_oracle:m-4"]
  end

  test "freeze: skip resolves without waiting for the owner", %{t0: _} do
    s = Swarm.start(shard: [freeze: :skip, owner_acks: false])
    t0 = Clock.now(s.clock)
    Client.Mock.push_verdict(s.mock, "m-5", "Yes")

    Swarm.send_owner(s, %{
      action: "create",
      oracle_id: "m-5",
      spec: Swarm.web_spec("m-5", t0 + 60)
    })

    Swarm.tick(s)
    Swarm.tick(s)
    assert Swarm.last(s, "oracle_ready")
    Clock.advance(s.clock, 120)
    Swarm.tick(s)
    Swarm.tick(s)
    Swarm.tick(s)
    assert Swarm.last(s, "freeze") == nil
    assert %{"result" => "resolved", "outcome" => "Yes"} = Swarm.last(s, "resolve")
    assert %{state: "resolved"} = Store.Memory.load_job("m-5")
  end

  test "invalid spec is rejected before any transaction", %{s: s} do
    Swarm.send_owner(s, %{
      action: "create",
      oracle_id: "bad",
      spec: %{"kind" => "web", "title" => ""}
    })

    assert %{"action" => "create_rejected", "errors" => [_ | _]} =
             Swarm.last(s, "create_rejected")

    assert Client.Mock.txs(s.mock) == %{}
  end

  test "a restart reuses the oracle already in the registry", %{s: s, t0: t0} do
    spec = Swarm.web_spec("m-6", t0 + 600)
    Swarm.send_owner(s, %{action: "create", oracle_id: "m-6", spec: spec})
    Swarm.tick(s)
    # lose the tx bookkeeping, as if the shard died after sending
    row = Store.Memory.load_job("m-6")
    Store.Memory.save_job("m-6", "preparing", Map.put(row.data, "tx", nil))
    s2 = %{s | bus: restart_shards(s)}
    Swarm.tick(s2)
    assert Swarm.last(s2, "oracle_ready")

    creates =
      s.mock |> Client.Mock.calls() |> Enum.count(fn {m, _, _} -> m == "create_oracle" end)

    assert creates == 1
  end

  defp restart_shards(s) do
    # a fresh bus re-hosting every object against the same store and mock
    {:ok, bus} = Genswarms.Oracle.Harness.start_link()
    alias Genswarms.Oracle.{Harness, Router, Shard}

    Harness.host(bus, :oracle_router, Router, %{
      owner: :owner,
      shard_count: 2,
      store_mod: Store.Memory
    })

    for i <- 0..1 do
      Harness.host(bus, String.to_atom("oracle_shard_#{i}"), Shard, %{
        shard: i,
        shard_count: 2,
        store_mod: Store.Memory,
        client_mod: Client.Mock,
        client_ctx: s.mock,
        factory: "0x00000000000000000000000000000000000fac01",
        now_ms_fn: fn -> Clock.now_ms(s.clock) end,
        async?: false,
        auto_tick: false,
        notify: false
      })
    end

    bus
  end
end

defmodule Genswarms.Oracle.AutoTickTest do
  # The shard's own timer drives the lifecycle (async steps, no manual ticks), and an
  # ack that makes work due sooner re-arms a timer set for a later deadline.
  use ExUnit.Case, async: false

  alias Genswarms.Oracle.Client
  alias Genswarms.Oracle.Test.{Clock, Swarm}

  defp wait_for(s, action, tries \\ 300) do
    case Swarm.last(s, action) do
      nil when tries > 0 ->
        Process.sleep(10)
        wait_for(s, action, tries - 1)

      m ->
        m
    end
  end

  test "create → ready → freeze → resolve with auto ticks" do
    s =
      Swarm.start(
        shard: [auto_tick: true, async?: true, poll_interval_ms: 0, min_backoff_ms: 60_000]
      )

    t0 = Clock.now(s.clock)
    # far-future resolution: the first armed timer is for the date
    Swarm.send_owner(s, %{
      action: "create",
      oracle_id: "a-1",
      spec: Swarm.web_spec("a-1", t0 + 3_600)
    })

    assert %{"oracle_address" => _} = wait_for(s, "oracle_ready")
    Swarm.send_owner(s, %{action: "ready_ack", oracle_id: "a-1"})

    Process.sleep(50)
    assert Swarm.last(s, "freeze") == nil

    # time passes; an operator tick (or the timer) finds it due
    Clock.advance(s.clock, 3_601)
    Client.Mock.push_verdict(s.mock, "a-1", "Yes")
    Swarm.send_owner(s, %{action: "tick", oracle_id: "a-1"})
    freeze = wait_for(s, "freeze")
    assert freeze

    # the ack makes work due now; the timer must re-arm without a manual tick
    Swarm.send_owner(s, %{action: "freeze_ack", oracle_id: "a-1", nonce: freeze["nonce"]})
    assert %{"result" => "resolved", "outcome" => "Yes"} = wait_for(s, "resolve")
  end
end
