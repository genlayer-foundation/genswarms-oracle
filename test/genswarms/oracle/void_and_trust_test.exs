defmodule Genswarms.Oracle.VoidAndTrustTest do
  use ExUnit.Case, async: false

  alias Genswarms.Oracle.{Client, Router, Shard, SourceCheck, Store}
  alias Genswarms.Oracle.Test.{Clock, Swarm}

  defp ready(s, id, extra) do
    t0 = Clock.now(s.clock)

    Swarm.send_owner(s, %{
      action: "create",
      oracle_id: id,
      spec: Swarm.web_spec(id, t0 + 86_400, extra)
    })

    Swarm.tick(s)
    Swarm.tick(s)
    Swarm.send_owner(s, %{action: "ready_ack", oracle_id: id})
    Swarm.last(s, "oracle_ready")
  end

  describe "admin void (announce → delay → execute)" do
    test "runs only for an operator and an oracle created with allow_admin_void" do
      s = Swarm.start()
      r = ready(s, "v-1", %{"allow_admin_void" => true, "void_delay_seconds" => 3_600})

      # not an operator: ignored
      Swarm.send_owner(s, %{action: "operator_void", oracle_id: "v-1", reason: "bad market"})
      Swarm.tick(s)
      assert Swarm.last(s, "void") == nil

      Swarm.send_owner(
        s,
        %{action: "operator_void", oracle_id: "v-1", reason: "bad market"},
        :oracle_router,
        :ops
      )

      Swarm.tick(s)
      Swarm.tick(s)
      announced = Swarm.last(s, "void")
      assert announced["status"] == "announced"
      assert announced["executable_at"] >= Clock.now(s.clock) + 3_000

      # nothing executes before the delay
      Swarm.tick(s, 60)
      assert Swarm.last(s, "resolve") == nil

      Clock.advance(s.clock, 3_600)
      Swarm.tick(s)
      Swarm.tick(s)
      Swarm.tick(s)
      assert %{"status" => "executed"} = Swarm.last(s, "void")

      assert %{"result" => "void", "reason" => "admin void: bad market"} =
               Swarm.last(s, "resolve")

      assert %{dict: %{"status" => "Void", "void_kind" => "admin"}} =
               Client.Mock.oracle(s.mock, r["oracle_address"])
    end

    test "can be cancelled before it executes" do
      s = Swarm.start()
      r = ready(s, "v-2", %{"allow_admin_void" => true, "void_delay_seconds" => 3_600})

      Swarm.send_owner(
        s,
        %{action: "operator_void", oracle_id: "v-2", reason: "oops"},
        :oracle_router,
        :ops
      )

      Swarm.tick(s)
      Swarm.tick(s)
      assert %{"status" => "announced"} = Swarm.last(s, "void")

      Swarm.send_owner(
        s,
        %{action: "operator_cancel_void", oracle_id: "v-2"},
        :oracle_router,
        :ops
      )

      Swarm.tick(s)
      Swarm.tick(s)
      assert %{"status" => "cancelled"} = Swarm.last(s, "void")
      Clock.advance(s.clock, 7_200)
      Swarm.tick(s)
      assert Swarm.last(s, "resolve") == nil

      assert %{dict: %{"status" => "Active", "void_announced_at" => ""}} =
               Client.Mock.oracle(s.mock, r["oracle_address"])
    end

    test "is refused when the oracle does not allow it" do
      s = Swarm.start()
      ready(s, "v-3", %{})

      Swarm.send_owner(
        s,
        %{action: "operator_void", oracle_id: "v-3", reason: "x"},
        :oracle_router,
        :ops
      )

      assert %{
               "status" => "refused",
               "reason" => "the oracle was not created with allow_admin_void"
             } = Swarm.last(s, "void")

      refute Enum.any?(Client.Mock.calls(s.mock), fn {m, _, _} -> m == "announce_void" end)
    end
  end

  describe "router trust" do
    test "only the owner creates; a forged shard result is dropped" do
      s = Swarm.start()

      Swarm.send_owner(
        s,
        %{
          action: "create",
          oracle_id: "t-1",
          spec: Swarm.web_spec("t-1", Clock.now(s.clock) + 60)
        },
        :oracle_router,
        :stranger
      )

      Swarm.tick(s)
      assert Store.Memory.load_job("t-1") == nil

      # t-1 belongs to exactly one shard; a result from the other one is not trusted
      owner = Shard.owner_shard("t-1", 2)
      other = String.to_atom("oracle_shard_#{1 - owner}")

      Swarm.send_owner(
        s,
        %{action: "resolve", oracle_id: "t-1", result: "resolved", outcome: "Yes"},
        :oracle_router,
        other
      )

      assert Swarm.last(s, "resolve") == nil
    end

    test "shard assignment is stable (pinned)" do
      assert Shard.owner_shard("501", 4) == :erlang.phash2("501", 4)
      assert Shard.owner_shard(501, 4) == 3
      st = %{store_mod: Store.Memory, shard_count: 4}
      Store.Memory.ensure_started()
      assert Router.assigned_shard("never-seen", st) == :erlang.phash2("never-seen", 4)
    end

    test "status replies from the store" do
      s = Swarm.start()
      ready(s, "t-2", %{})
      Swarm.send_owner(s, %{action: "status", oracle_id: "t-2"})

      assert %{"job" => %{"state" => "waiting_resolution", "oracle_address" => "0x" <> _}} =
               Swarm.last(s, "status")
    end
  end

  describe "production guards" do
    setup do
      Store.Memory.ensure_started()
      {:ok, mock} = Client.Mock.start_link()
      {:ok, mock: mock}
    end

    test "a shard refuses the mock client in prod", %{mock: mock} do
      assert {:error, :mock_client_refused_in_prod} =
               Shard.init(%{
                 shard: 0,
                 shard_count: 1,
                 client_mod: Client.Mock,
                 client_ctx: mock,
                 mode: :prod,
                 factory: "0x1"
               })
    end

    test "a shard refuses the memory store and a missing factory in prod" do
      defmodule LiveClient do
        def mode(_), do: :live
      end

      assert {:error, :ephemeral_store_refused_in_prod} =
               Shard.init(%{
                 shard: 0,
                 shard_count: 1,
                 client_mod: LiveClient,
                 mode: :prod,
                 factory: "0x1"
               })

      assert {:error, :factory_not_configured} =
               Shard.init(%{
                 shard: 0,
                 shard_count: 1,
                 client_mod: LiveClient,
                 mode: :prod,
                 allow_ephemeral: true
               })
    end

    test "source check refuses the mock client in prod", %{mock: mock} do
      assert {:error, :mock_client_refused_in_prod} =
               SourceCheck.init(%{client_mod: Client.Mock, client_ctx: mock, mode: :prod})
    end
  end
end
