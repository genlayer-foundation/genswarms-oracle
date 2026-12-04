defmodule Genswarms.Oracle.Health do
  @moduledoc """
  Health monitor for the oracle keeper (S16). Every `interval_ms` it takes readings and
  sends **transitions** to the notification sinks (`:health_down` after
  `fail_threshold` consecutive bad readings, `:health_up` on the first good one), so a
  sustained problem alerts once, not every minute.

  Checks:

    * `client` — `client_mod.health(ctx)` (chain RPC reachable), when implemented
    * `{:stall, id}` — a job still in `waiting_resolution`, `waiting_freeze`,
      `resolving` or `polling` more than `stall_grace_sec` (6 h) after its resolution
      date
    * `{:prepare_stall, id}` — a job in `preparing` / `anchoring` for more than
      `prepare_stall_sec` (1 h)
    * `{:unacked, id}` — the owner has not acked a delivery after `unacked_after` (8)
      re-sends

  `{"action":"health"}` replies with the current check states.
  """

  # genswarms object (ObjectHandler callbacks by convention; genswarms is a peer dep).

  alias Genswarms.Oracle.{Job, Notify}

  @stall_states ~w(waiting_resolution waiting_freeze resolving polling)
  @prepare_states ~w(preparing anchoring)
  @ack_states ~w(waiting_ready_ack waiting_freeze awaiting_ack)

  def init(config) do
    config = Map.new(config)

    state = %{
      store_mod: Map.fetch!(config, :store_mod),
      spec_mod: Map.get(config, :spec_mod, Genswarms.Oracle.Spec.Neutral),
      client_mod: Map.get(config, :client_mod),
      client_ctx: Map.get(config, :client_ctx),
      notify: Map.get(config, :notify),
      interval_ms: Map.get(config, :interval_ms, 60_000),
      fail_threshold: Map.get(config, :fail_threshold, 2),
      stall_grace_sec: Map.get(config, :stall_grace_sec, 6 * 60 * 60),
      prepare_stall_sec: Map.get(config, :prepare_stall_sec, 60 * 60),
      unacked_after: Map.get(config, :unacked_after, 8),
      now_s: Map.get(config, :now_s, fn -> System.os_time(:second) end),
      auto_tick: Map.get(config, :auto_tick, true),
      checks: %{}
    }

    if state.auto_tick, do: Process.send_after(self(), :health_tick, state.interval_ms)
    {:ok, state}
  end

  def interface, do: %{"health" => %{input: ~s({"action":"health"}), output: "check states JSON"}}

  def handle_message(_from, content, state) do
    case Jason.decode(content) do
      {:ok, %{"action" => "health"}} ->
        checks = Map.new(state.checks, fn {k, v} -> {check_name(k), to_string(v.state)} end)
        {:reply, Jason.encode!(%{action: "health", checks: checks}), state}

      {:ok, %{"action" => "health_tick"}} ->
        {:noreply, run(state)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(:health_tick, state) do
    state = run(state)
    if state.auto_tick, do: Process.send_after(self(), :health_tick, state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @doc "One round: readings → debounce → alerts. Public for tests."
  def run(state) do
    readings = readings(state)
    {checks, alerts} = evaluate(state.checks, readings, state.fail_threshold)

    Enum.each(alerts, fn %{check: c, transition: t, detail: d} ->
      event = if t == :down, do: :health_down, else: :health_up
      level = if t == :down, do: :error, else: :info
      Notify.emit(state.notify, event, level, %{check: check_name(c), detail: d})
    end)

    %{state | checks: checks}
  end

  def readings(state) do
    now = state.now_s.()

    client =
      if state.client_mod && function_exported?(state.client_mod, :health, 1) do
        case state.client_mod.health(state.client_ctx) do
          :ok -> %{client: {:ok, "client healthy"}}
          {:error, r} -> %{client: {:bad, "client unhealthy: #{inspect(r)}"}}
        end
      else
        %{}
      end

    jobs =
      state.store_mod.load_jobs(Job.live_states())
      |> Enum.flat_map(fn %{id: id, state: st, data: d} ->
        job_readings(id, st, d, now, state)
      end)
      |> Map.new()

    cleared =
      state.checks
      |> Map.keys()
      |> Enum.filter(&(is_tuple(&1) and not Map.has_key?(jobs, &1)))
      |> Map.new(&{&1, {:ok, "#{check_name(&1)} cleared"}})

    client |> Map.merge(cleared) |> Map.merge(jobs)
  end

  defp job_readings(id, st, d, now, state) do
    stall =
      if st in @stall_states do
        case state.spec_mod.deadline(d["spec"] || %{}) do
          {:ok, deadline} when now >= deadline + state.stall_grace_sec ->
            [
              {{:stall, id},
               {:bad,
                "oracle #{id} still #{st} #{now - deadline}s after its resolution date; last_status=#{d["last_status"]} last_error=#{d["last_error"]}"}}
            ]

          {:ok, _} ->
            [{{:stall, id}, {:ok, "oracle #{id} within its resolution grace"}}]

          _ ->
            []
        end
      else
        []
      end

    prepare =
      case {st in @prepare_states, d["created_at"]} do
        {true, created}
        when is_integer(created) and now - div(created, 1000) >= state.prepare_stall_sec ->
          [
            {{:prepare_stall, id},
             {:bad,
              "oracle #{id} still #{st} after #{now - div(created, 1000)}s; last_error=#{d["last_error"]}"}}
          ]

        _ ->
          []
      end

    unacked =
      if st in @ack_states and (d["attempt"] || 0) > state.unacked_after,
        do: [
          {{:unacked, id},
           {:bad, "oracle #{id} #{st}: owner has not acked after #{d["attempt"]} sends"}}
        ],
        else: []

    stall ++ prepare ++ unacked
  end

  @doc """
  Transition + N-consecutive-fail debounce. `checks :: %{name => %{state, bad_streak}}`,
  `readings :: %{name => {:ok | :bad, detail}}`. Returns `{checks, alerts}`.
  """
  def evaluate(checks, readings, threshold) do
    {cs, alerts} =
      Enum.reduce(readings, {checks, []}, fn {name, {oc, detail}}, {cs, alerts} ->
        prev = Map.get(cs, name, %{state: :ok, bad_streak: 0})
        {new, alert} = step(prev, oc, detail, threshold)
        alerts = if alert, do: [Map.put(alert, :check, name) | alerts], else: alerts
        {Map.put(cs, name, new), alerts}
      end)

    {cs, Enum.reverse(alerts)}
  end

  defp step(%{state: :bad}, :ok, detail, _thr),
    do: {%{state: :ok, bad_streak: 0}, %{transition: :up, detail: detail}}

  defp step(_prev, :ok, _detail, _thr), do: {%{state: :ok, bad_streak: 0}, nil}

  defp step(%{state: :bad, bad_streak: bs}, :bad, _detail, _thr),
    do: {%{state: :bad, bad_streak: bs + 1}, nil}

  defp step(%{state: :ok, bad_streak: bs}, :bad, detail, thr) do
    streak = bs + 1

    if streak >= thr,
      do: {%{state: :bad, bad_streak: streak}, %{transition: :down, detail: detail}},
      else: {%{state: :ok, bad_streak: streak}, nil}
  end

  defp check_name({kind, id}), do: "#{kind}:#{id}"
  defp check_name(name), do: to_string(name)
end
