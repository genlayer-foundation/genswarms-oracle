defmodule Genswarms.Oracle.Harness do
  @moduledoc """
  A tiny in-process stand-in for a genswarms swarm, for tests and local development:
  hosts object handlers in GenServers and routes their messages, so the oracle objects
  run end to end without the genswarms runtime.

      {:ok, bus} = Harness.start_link()
      Harness.host(bus, :oracle_router, Genswarms.Oracle.Router, %{owner: :owner, …})
      Harness.send_msg(bus, :oracle_router, :owner, ~s({"action":"create",…}))
      Harness.inbox(bus, :owner)     # messages delivered to names nobody hosts

  `deliver_fn` is injected into each hosted object's config. `{:reply, r, st}` from a
  handler is delivered back to the sender. Not a production runtime: no topology
  checks, no supervision of handlers.
  """

  use GenServer

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  def host(bus, name, handler, config) do
    config =
      config |> Map.new() |> Map.put(:deliver_fn, deliver_fn(bus)) |> Map.put_new(:name, name)

    {:ok, pid} = GenServer.start(__MODULE__.Host, {bus, name, handler, config})
    GenServer.call(bus, {:register, name, pid})
    {:ok, pid}
  end

  def deliver_fn(bus), do: fn to, from, json -> send_msg(bus, to, from, json) end

  def send_msg(bus, to, from, json), do: GenServer.cast(bus, {:deliver, to, from, json})

  @doc "Messages delivered to `name` (an unhosted name), oldest first, decoded."
  def inbox(bus, name), do: GenServer.call(bus, {:inbox, name})
  def clear(bus, name), do: GenServer.call(bus, {:clear, name})
  def pid(bus, name), do: GenServer.call(bus, {:pid, name})

  @doc "Wait until all hosts and the bus have drained their mailboxes."
  def settle(bus, rounds \\ 3) do
    for _ <- 1..rounds do
      GenServer.call(bus, :hosts) |> Enum.each(fn pid -> :sys.get_state(pid) end)
      :sys.get_state(bus)
    end

    :ok
  end

  @impl true
  def init(_opts), do: {:ok, %{hosts: %{}, inbox: %{}}}

  @impl true
  def handle_call({:register, name, pid}, _from, s),
    do: {:reply, :ok, put_in(s.hosts[to_string(name)], pid)}

  def handle_call({:inbox, name}, _from, s),
    do: {:reply, Enum.reverse(Map.get(s.inbox, to_string(name), [])), s}

  def handle_call({:clear, name}, _from, s),
    do: {:reply, :ok, put_in(s.inbox[to_string(name)], [])}

  def handle_call({:pid, name}, _from, s), do: {:reply, Map.get(s.hosts, to_string(name)), s}
  def handle_call(:hosts, _from, s), do: {:reply, Map.values(s.hosts), s}

  @impl true
  def handle_cast({:deliver, to, from, json}, s) do
    case Map.get(s.hosts, to_string(to)) do
      nil ->
        msg =
          case Jason.decode(json) do
            {:ok, m} -> Map.put(m, "_from", to_string(from))
            _ -> %{"_raw" => json, "_from" => to_string(from)}
          end

        {:noreply, update_in(s.inbox[to_string(to)], &[msg | &1 || []])}

      pid ->
        GenServer.cast(pid, {:message, from, json})
        {:noreply, s}
    end
  end

  defmodule Host do
    @moduledoc false
    use GenServer

    @impl true
    def init({bus, name, handler, config}) do
      case handler.init(config) do
        {:ok, st} ->
          {:ok, %{bus: bus, name: name, handler: handler, st: st}}

        {:ok, st, {:send, to, content}} ->
          Genswarms.Oracle.Harness.send_msg(bus, to, name, content)
          {:ok, %{bus: bus, name: name, handler: handler, st: st}}

        {:error, reason} ->
          {:stop, reason}
      end
    end

    @impl true
    def handle_cast({:message, from, json}, s),
      do: {:noreply, apply_ret(s.handler.handle_message(from, json, s.st), from, s)}

    @impl true
    def handle_info(msg, s) do
      if function_exported?(s.handler, :handle_info, 2),
        do: {:noreply, apply_ret(s.handler.handle_info(msg, s.st), nil, s)},
        else: {:noreply, s}
    end

    defp apply_ret({:reply, resp, st}, from, s) do
      if from, do: Genswarms.Oracle.Harness.send_msg(s.bus, from, s.name, resp)
      %{s | st: st}
    end

    defp apply_ret({:send, to, content, st}, _from, s) do
      Genswarms.Oracle.Harness.send_msg(s.bus, to, s.name, content)
      %{s | st: st}
    end

    defp apply_ret({:noreply, st}, _from, s), do: %{s | st: st}
    defp apply_ret({:broadcast, _c, st}, _from, s), do: %{s | st: st}
  end
end
