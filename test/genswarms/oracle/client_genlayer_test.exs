defmodule Genswarms.Oracle.Client.GenLayerTest do
  use ExUnit.Case, async: true

  alias Genswarms.Oracle.Client.GenLayer, as: C

  @outbox "0x2222222222222222222222222222222222222222"

  defp ctx(opts), do: C.new([network: :bradbury] ++ opts)

  test "create_message_fees adds a shared totalMessageFees pool to create_oracle" do
    c = ctx(create_message_fees: 2_000)

    assert C.method_opts(c, "create_oracle") == [fee_opts: [total_message_fees: 2_000]]
    assert C.method_opts(c, "resolve_with_attempt") == []
  end

  test "explicit message allocations replace the pool" do
    allocations = [[message_type: :internal, recipient: @outbox, budget: 2_000]]

    c =
      ctx(
        create_message_fees: 2_000,
        write_opts: %{"create_oracle" => [message_allocations: allocations]}
      )

    opts = C.method_opts(c, "create_oracle")
    assert opts[:message_allocations] == allocations
    refute Keyword.has_key?(opts, :fee_opts)
  end

  test "explicit fees are left alone" do
    c = ctx(create_message_fees: 2_000, write_opts: %{"create_oracle" => [fees: :given]})
    assert C.method_opts(c, "create_oracle") == [fees: :given]
  end

  test "no pool by default" do
    assert C.method_opts(ctx([]), "create_oracle") == []
  end
end
