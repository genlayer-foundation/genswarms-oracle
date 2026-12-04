defmodule Genswarms.Oracle.Notify.Logger do
  @moduledoc "Default sink: one structured `Logger` line per event."
  @behaviour Genswarms.Oracle.Notify
  require Logger

  @impl true
  def notify(event, level, payload, _opts) do
    Logger.log(level_for(level), "[oracle] #{event} #{Jason.encode!(safe(payload))}")
    :ok
  end

  defp level_for(l) when l in [:info, :warning, :error, :debug], do: l
  defp level_for(_), do: :info

  defp safe(p) when is_map(p), do: Map.new(p, fn {k, v} -> {k, safe(v)} end)
  defp safe(l) when is_list(l), do: Enum.map(l, &safe/1)

  defp safe(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v) or is_atom(v),
    do: v

  defp safe(v), do: inspect(v)
end
