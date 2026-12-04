defmodule Genswarms.Oracle.EvidenceReader.Static do
  @moduledoc """
  Fixture reader for development and tests: returns the items in `items:` (or the
  result of `fun: fn query -> … end`). Never back a production oracle with it.
  """
  @behaviour Genswarms.Oracle.EvidenceReader

  @impl true
  def find(query, opts) do
    case Keyword.get(opts, :fun) do
      f when is_function(f, 1) -> f.(query)
      _ -> {:ok, Keyword.get(opts, :items, [])}
    end
  end
end
