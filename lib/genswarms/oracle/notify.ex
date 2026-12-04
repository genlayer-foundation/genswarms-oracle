defmodule Genswarms.Oracle.Notify do
  @moduledoc """
  The notification-sink behaviour (S16): alerts and announcements leave the oracle
  objects only through a sink, never a hard-wired chat.

      config: %{notify: {Genswarms.Oracle.Notify.Logger, []}}
      config: %{notify: [{Genswarms.Oracle.Notify.Logger, []},
                         {Genswarms.Oracle.Notify.Object, target: :ops_bridge}]}

  Events (atoms) and their payload keys are listed in the README ("Events").
  `level` is `:info`, `:warning` or `:error`. A sink must not raise; failures are
  logged and swallowed so an outage in a sink never stops resolution.
  """

  require Logger

  @callback notify(event :: atom(), level :: atom(), payload :: map(), opts :: keyword()) ::
              :ok | {:error, term()}

  @doc "Send `event` to every configured sink."
  def emit(sinks, event, level, payload) do
    sinks
    |> normalize()
    |> Enum.each(fn {mod, opts} ->
      try do
        mod.notify(event, level, payload, opts)
      rescue
        e -> Logger.warning("[oracle notify] #{inspect(mod)} raised: #{Exception.message(e)}")
      catch
        kind, reason ->
          Logger.warning("[oracle notify] #{inspect(mod)} #{kind}: #{inspect(reason)}")
      end
    end)

    :ok
  end

  def normalize(nil), do: [{Genswarms.Oracle.Notify.Logger, []}]
  def normalize(false), do: []
  def normalize({mod, opts}) when is_atom(mod), do: [{mod, opts}]
  def normalize(mod) when is_atom(mod), do: [{mod, []}]
  def normalize(fun) when is_function(fun, 3), do: [{Genswarms.Oracle.Notify.Fun, fun: fun}]
  def normalize(list) when is_list(list), do: Enum.flat_map(list, &normalize/1)
end
