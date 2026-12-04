defmodule Genswarms.Oracle.KeysAndStoreTest do
  use ExUnit.Case, async: false

  alias Genswarms.Oracle.{ActionKey, ActionRunner, Store, StoreConformance}

  describe "action keys (pinned: the format is the idempotency chain)" do
    test "gateway and runner keys" do
      job = %{id: "m-1", state: "resolving", submission: nil}
      assert ActionKey.gateway_key(job, "resolve_oracle") == "resolve_oracle:m-1"
      assert ActionKey.runner_key(job, "resolve_oracle") == "m-1:resolve_oracle"

      sub = %{job | submission: %{"attempt" => 2}}
      assert ActionKey.gateway_key(sub, "resolve_oracle") == "resolve_oracle:m-1:submission:2"
      assert ActionKey.runner_key(sub, "resolve_oracle") == "m-1:resolve_oracle:submission:2"

      assert ActionKey.gateway_key(Map.put(job, :commitment, "0xabc"), "prepare_oracle") ==
               "prepare_oracle:0xabc"

      assert ActionKey.tx_key("resolve_oracle:m-1", 0) == "resolve_oracle:m-1"
      assert ActionKey.tx_key("resolve_oracle:m-1", 2) == "resolve_oracle:m-1:tx:2"
    end

    test "attempt keys fit the contract limit and avoid the reserved prefix" do
      job = %{id: String.duplicate("a", 150), submission: %{"attempt" => 99}}
      key = ActionKey.gateway_key(job, "resolve_oracle")
      assert String.length(key) <= Genswarms.Oracle.IntelligentOracle.max_attempt_key()
      refute String.starts_with?(key, "auto:")
    end
  end

  describe "store" do
    setup do
      Store.Memory.ensure_started()
      Store.Memory.reset()
      :ok
    end

    test "memory store passes the conformance suite" do
      assert StoreConformance.run!(Store.Memory) == :ok
    end

    test "action runner replays a completed action and re-runs a failed one" do
      calls = :counters.new(1, [])

      fun = fn r ->
        fn ->
          :counters.add(calls, 1, 1)
          r
        end
      end

      assert {:ok, %{"tx_id" => "0x1"}} =
               ActionRunner.run(
                 Store.Memory,
                 "m",
                 "k",
                 "key-1",
                 %{},
                 fun.({:ok, %{"tx_id" => "0x1"}})
               )

      assert {:ok, %{"tx_id" => "0x1"}} =
               ActionRunner.run(
                 Store.Memory,
                 "m",
                 "k",
                 "key-1",
                 %{},
                 fun.({:ok, %{"tx_id" => "0x2"}})
               )

      assert :counters.get(calls, 1) == 1

      assert {:transport_error, _} =
               ActionRunner.run(
                 Store.Memory,
                 "m",
                 "k",
                 "key-2",
                 %{},
                 fun.({:transport_error, :timeout})
               )

      assert {:ok, _} =
               ActionRunner.run(
                 Store.Memory,
                 "m",
                 "k",
                 "key-2",
                 %{},
                 fun.({:ok, %{"tx_id" => "0x3"}})
               )

      assert :counters.get(calls, 1) == 3
    end
  end
end
