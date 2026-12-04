defmodule Genswarms.Oracle.Notify.Object do
  @moduledoc """
  Sink that delivers `{"action": "oracle_event", "event", "level", "payload"}` JSON to a
  swarm object or agent (`target:`), e.g. a chat bridge the host owns. Options:
  `target:` (required), `from:` (default `:oracle_notify`), `deliver_fn:`
  (`fn to, from, json -> :ok end`; default `ObjectServer.deliver_message/4` under
  `swarm_name:`).
  """
  @behaviour Genswarms.Oracle.Notify

  @impl true
  def notify(event, level, payload, opts) do
    target = Keyword.fetch!(opts, :target)
    from = Keyword.get(opts, :from, :oracle_notify)

    json =
      Jason.encode!(%{
        action: "oracle_event",
        event: event,
        level: level,
        payload: Genswarms.Oracle.Deliver.jsonable(payload)
      })

    deliver =
      Keyword.get(opts, :deliver_fn) ||
        Genswarms.Oracle.Deliver.default(Keyword.fetch!(opts, :swarm_name))

    deliver.(target, from, json)
    :ok
  end
end
