defmodule Genswarms.Oracle.HealthTest do
  use ExUnit.Case, async: false

  alias Genswarms.Oracle.{Health, Job, Store}

  test "debounce: down after N bad readings, once; up on the first good one" do
    {c, []} = Health.evaluate(%{}, %{rpc: {:bad, "x"}}, 2)
    {c, [%{transition: :down, check: :rpc}]} = Health.evaluate(c, %{rpc: {:bad, "x"}}, 2)
    {c, []} = Health.evaluate(c, %{rpc: {:bad, "x"}}, 2)
    {_c, [%{transition: :up}]} = Health.evaluate(c, %{rpc: {:ok, "y"}}, 2)
  end

  test "a job stuck past its resolution date alerts through the sink" do
    Store.Memory.ensure_started()
    Store.Memory.reset()
    {:ok, events} = Agent.start_link(fn -> [] end)
    spec = %{"id" => "h-1", "kind" => "web", "resolution_date" => "2030-01-01T00:00:00Z"}
    job = Job.new("h-1", 0, spec, 0) |> Map.put(:state, "polling")
    Store.Memory.save_job("h-1", "polling", Job.to_data(job))
    deadline = 1_893_456_000

    {:ok, st} =
      Health.init(%{
        store_mod: Store.Memory,
        auto_tick: false,
        fail_threshold: 1,
        now_s: fn -> deadline + 7 * 3_600 end,
        notify:
          {Genswarms.Oracle.Notify.Fun,
           fun: fn e, l, p -> Agent.update(events, &[{e, l, p} | &1]) end}
      })

    st = Health.run(st)
    assert [{:health_down, :error, %{check: "stall:h-1"}}] = Agent.get(events, & &1)
    Health.run(st)
    assert length(Agent.get(events, & &1)) == 1
  end
end
