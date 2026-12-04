defmodule Genswarms.Oracle.Notify.Fun do
  @moduledoc "Sink wrapping `fn event, level, payload -> _ end` (tests, quick hooks)."
  @behaviour Genswarms.Oracle.Notify

  @impl true
  def notify(event, level, payload, opts) do
    Keyword.fetch!(opts, :fun).(event, level, payload)
    :ok
  end
end
