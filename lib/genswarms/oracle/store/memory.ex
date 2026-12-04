defmodule Genswarms.Oracle.Store.Memory do
  @moduledoc """
  In-memory `Genswarms.Oracle.Store` (a named Agent) for development and tests. It does
  not survive a node restart, so the shard refuses it in `mode: :prod` unless started
  with `allow_ephemeral: true`.

  Rows round-trip through JSON so tests see exactly what a real database returns
  (string keys, no atoms, no tuples).
  """

  @behaviour Genswarms.Oracle.Store

  use Agent

  @name __MODULE__

  def start_link(_opts \\ []),
    do: Agent.start_link(fn -> empty() end, name: @name)

  def ensure_started do
    case Agent.start(fn -> empty() end, name: @name) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end
  end

  def reset, do: Agent.update(@name, fn _ -> empty() end)
  def dump, do: Agent.get(@name, & &1)

  defp empty, do: %{jobs: %{}, actions: %{}, verdicts: %{}}

  @impl true
  def save_job(id, state, data) do
    row = %{id: to_string(id), state: state, data: json(data)}
    Agent.update(@name, &put_in(&1, [:jobs, row.id], row))
  end

  @impl true
  def load_job(id), do: Agent.get(@name, &get_in(&1, [:jobs, to_string(id)]))

  @impl true
  def load_jobs(:all),
    do: Agent.get(@name, &(&1.jobs |> Map.values() |> Enum.sort_by(fn r -> r.id end)))

  def load_jobs(states) when is_list(states),
    do: Enum.filter(load_jobs(:all), &(&1.state in states))

  @impl true
  def save_action(key, oracle_id, kind, status, request, result, last_error) do
    row = %{
      action_key: key,
      oracle_id: to_string(oracle_id),
      kind: kind,
      status: status,
      request: json(request),
      result: json(result),
      last_error: last_error
    }

    Agent.update(@name, &put_in(&1, [:actions, key], row))
  end

  @impl true
  def load_action(key), do: Agent.get(@name, &get_in(&1, [:actions, key]))

  @impl true
  def source_verdict(key, ttl_s, now_s) do
    case Agent.get(@name, &get_in(&1, [:verdicts, key])) do
      %{verified_at: at, result: result} when now_s - at <= ttl_s -> result
      _ -> nil
    end
  end

  @impl true
  def save_source_verdict(key, result, verified_at) do
    Agent.update(
      @name,
      &put_in(&1, [:verdicts, key], %{result: json(result), verified_at: verified_at})
    )
  end

  defp json(nil), do: nil
  defp json(v), do: v |> Jason.encode!() |> Jason.decode!()
end
