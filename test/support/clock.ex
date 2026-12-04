defmodule Genswarms.Oracle.Test.Clock do
  @moduledoc false
  # A shared, settable clock (unix seconds) for the shard (ms) and the mock (s).

  def start(at) do
    {:ok, pid} = Agent.start_link(fn -> at end)
    pid
  end

  def now(c), do: Agent.get(c, & &1)
  def now_ms(c), do: now(c) * 1000
  def advance(c, s), do: Agent.update(c, &(&1 + s))
  def set(c, at), do: Agent.update(c, fn _ -> at end)
end
