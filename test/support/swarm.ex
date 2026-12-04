defmodule Genswarms.Oracle.Test.Swarm do
  @moduledoc false
  # Builds a router + shards + source check on the in-process harness, backed by
  # Client.Mock and Store.Memory, with a shared clock. The owner is unhosted: its
  # messages land in Harness.inbox(bus, :owner).

  alias Genswarms.Oracle.{Client, Harness, Router, Shard, SourceCheck, Store}
  alias Genswarms.Oracle.Test.Clock

  @public {93, 184, 216, 34}

  def resolver, do: fn _host -> {:ok, [@public]} end

  def start(opts \\ []) do
    t0 = Keyword.get(opts, :t0, 1_900_000_000)
    clock = Clock.start(t0)
    Store.Memory.ensure_started()
    Store.Memory.reset()

    {:ok, mock} =
      Client.Mock.start_link(
        Keyword.merge([now_fn: fn -> Clock.now(clock) end], Keyword.get(opts, :mock, []))
      )

    {:ok, bus} = Harness.start_link()
    shard_count = Keyword.get(opts, :shard_count, 2)
    sinks = Keyword.get(opts, :notify, false)

    Harness.host(bus, :oracle_router, Router, %{
      owner: :owner,
      shard_count: shard_count,
      store_mod: Store.Memory,
      operator_sources: Keyword.get(opts, :operator_sources, [:ops]),
      evidence_sources: [:owner, :finder],
      finder: Keyword.get(opts, :finder)
    })

    for i <- 0..(shard_count - 1) do
      Harness.host(
        bus,
        String.to_atom("oracle_shard_#{i}"),
        Shard,
        Map.merge(
          %{
            shard: i,
            shard_count: shard_count,
            store_mod: Store.Memory,
            client_mod: Client.Mock,
            client_ctx: mock,
            factory: "0x00000000000000000000000000000000000fac01",
            now_ms_fn: fn -> Clock.now_ms(clock) end,
            async?: false,
            auto_tick: false,
            poll_interval_ms: 1_000,
            min_backoff_ms: 1_000,
            resolver: resolver(),
            notify: sinks,
            finder: Keyword.get(opts, :finder)
          },
          Map.new(Keyword.get(opts, :shard, []))
        )
      )
    end

    Harness.host(bus, :oracle_source_check, SourceCheck, %{
      requesters: [:owner],
      client_mod: Client.Mock,
      client_ctx: mock,
      contract: "0x00000000000000000000000000000000000005c1",
      store_mod: Store.Memory,
      resolver: resolver(),
      now_s: fn -> Clock.now(clock) end,
      sleep_fn: fn _ -> :ok end,
      poll_interval_ms: 1
    })

    %{bus: bus, mock: mock, clock: clock}
  end

  def send_owner(%{bus: bus}, msg, to \\ :oracle_router, from \\ :owner) do
    Harness.send_msg(bus, to, from, Jason.encode!(msg))
    Harness.settle(bus)
  end

  @doc "Advance the clock and tick every shard."
  def tick(%{clock: clock} = s, advance_s \\ 2) do
    Clock.advance(clock, advance_s)
    send_owner(s, %{action: "tick"})
  end

  def inbox(%{bus: bus}, name \\ :owner), do: Harness.inbox(bus, name)
  def clear(%{bus: bus}, name \\ :owner), do: Harness.clear(bus, name)

  def actions(s, name \\ :owner), do: s |> inbox(name) |> Enum.map(& &1["action"])

  def last(s, action, name \\ :owner),
    do: s |> inbox(name) |> Enum.filter(&(&1["action"] == action)) |> List.last()

  @doc "Wait for an async message (source check tasks)."
  def await(s, action, name \\ :owner, tries \\ 200) do
    case last(s, action, name) do
      nil when tries > 0 ->
        Process.sleep(10)
        Harness.settle(s.bus)
        await(s, action, name, tries - 1)

      msg ->
        msg
    end
  end

  def web_spec(id, resolution_at, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "kind" => "web",
        "title" => "Will the example team win the final?",
        "description" => "Resolves from the official results page.",
        "outcomes" => ["Yes", "No"],
        "rules" => ["The official final score decides."],
        "resolution_date" => Genswarms.Oracle.Time.iso(resolution_at),
        "sources" => %{"domains" => ["example.org"]}
      },
      extra
    )
  end
end
