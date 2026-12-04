defmodule Genswarms.Oracle.Deliver do
  @moduledoc """
  Message delivery between objects. Every object takes an injected
  `deliver_fn :: fn to, from, json -> :ok end`; the default resolves
  `Genswarms.Objects.ObjectServer.deliver_message/4` at runtime, so this package does
  not depend on genswarms at compile time (design open question 4: inject).
  """

  @object_server Genswarms.Objects.ObjectServer

  def default(swarm_name) do
    fn to, from, json ->
      apply(@object_server, :deliver_message, [swarm_name, to, from, json])
      :ok
    end
  end

  @doc "JSON-safe copy (atoms → strings, tuples → inspect)."
  def jsonable(%_{} = s), do: inspect(s)
  def jsonable(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), jsonable(v)} end)
  def jsonable(l) when is_list(l), do: Enum.map(l, &jsonable/1)
  def jsonable(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  def jsonable(a) when is_atom(a), do: Atom.to_string(a)
  def jsonable(v), do: inspect(v)
end
