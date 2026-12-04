defmodule Genswarms.Oracle.LiveTest do
  # Read-only checks against a live GenLayer network. Never writes, never needs a key.
  #   GENLAYER_NETWORK=bradbury ORACLE_FACTORY=0x… mix test --only live
  use ExUnit.Case, async: false

  @moduletag :live

  alias Genswarms.Oracle.Client.GenLayer, as: C

  setup do
    net = String.to_atom(System.get_env("GENLAYER_NETWORK", "bradbury"))

    overrides =
      Enum.reject(
        [
          genlayer_rpc: System.get_env("GENLAYER_NODE_RPC"),
          chain_rpc: System.get_env("GENLAYER_CHAIN_RPC")
        ],
        &is_nil(elem(&1, 1))
      )

    network = Genswarms.GenLayer.Network.profile(net, overrides)
    # Reads need no signer and no chain (Genswarms.Evm.Chain requires a signer): a
    # read-only client is enough for gen_call.
    ctx = C.new(network: network)

    {:ok,
     ctx: ctx,
     factory: System.get_env("ORACLE_FACTORY"),
     source_check: System.get_env("SOURCE_CHECK_CONTRACT")}
  end

  test "factory registry is readable and the newest deployed oracle's get_dict has the v2 shape",
       %{ctx: ctx, factory: f} do
    f || flunk("set ORACLE_FACTORY")
    assert {:ok, n} = C.read(ctx, f, "get_oracle_count", [])
    assert is_integer(n)

    entries =
      for i <- (n - 1)..max(n - 10, 0)//-1, n > 0 do
        assert {:ok, %{"address" => a, "kind" => _, "owner" => _, "prediction_market_id" => _}} =
                 C.read(ctx, f, "get_oracle", [i])

        a
      end

    # A registered oracle is deployed only once its create transaction finalizes (about
    # 30 minutes on Bradbury), so the newest entries may not answer yet: "contract not found".
    dicts =
      Enum.flat_map(entries, fn a ->
        case C.read(ctx, a, "get_dict", []) do
          {:ok, d} -> [d]
          {:error, {:rpc_error, "gen_call", %{"message" => "contract not found" <> _}}} -> []
          other -> flunk("get_dict #{a}: #{inspect(other)}")
        end
      end)

    if entries != [] and dicts == [],
      do: IO.puts("note: none of the newest #{length(entries)} oracles is deployed yet")

    for d <- Enum.take(dicts, 1),
        k <- ~w(status outcome outcome_code attempts void_executable_at),
        do: assert(Map.has_key?(d, k), k)
  end

  test "SourceCheck statuses match the keeper's", %{ctx: ctx, source_check: sc} do
    sc || flunk("set SOURCE_CHECK_CONTRACT")
    assert {:ok, statuses} = C.read(ctx, sc, "get_statuses", [])
    assert Enum.sort(statuses) == Enum.sort(Genswarms.Oracle.SourceCheck.statuses())
  end
end
