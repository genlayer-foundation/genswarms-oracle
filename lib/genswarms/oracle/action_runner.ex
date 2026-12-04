defmodule Genswarms.Oracle.ActionRunner do
  @moduledoc """
  Idempotency wrapper around external actions. Every action intent is written to the
  `Store` action ledger before the call (`started`) and after it (`completed`,
  `transport_error`, `error`, `pending`). A **completed** action is replayed from the
  ledger after a restart instead of being called again; anything else re-runs.

  Results are tagged tuples: `{:ok, value}`, `{:undetermined, value}`, `{:error, r}`,
  `{:transport_error, r}`, `:pending`, `:none`. Values must be JSON-encodable.
  """

  @completed "completed"

  def run(store, oracle_id, kind, action_key, request, fun)
      when is_binary(kind) and is_binary(action_key) and is_function(fun, 0) do
    case store.load_action(action_key) do
      %{status: @completed, result: result} ->
        decode(result)

      _ ->
        :ok = store.save_action(action_key, oracle_id, kind, "started", request, nil, nil)
        result = fun.()
        {status, last_error} = status_for(result)

        store.save_action(
          action_key,
          oracle_id,
          kind,
          status,
          request,
          encode(result),
          last_error
        )

        result
    end
  end

  # Only a definite answer completes an action. A transport failure or a refusal is
  # retryable and must never replay as a final result.
  defp status_for({:ok, _}), do: {@completed, nil}
  defp status_for({:undetermined, _}), do: {@completed, nil}
  defp status_for(:none), do: {@completed, nil}
  defp status_for({:transport_error, r}), do: {"transport_error", inspect(r)}
  defp status_for({:error, r}), do: {"error", inspect(r)}
  defp status_for(_), do: {"pending", nil}

  def encode({:ok, v}), do: %{"shape" => "ok", "value" => v}
  def encode({:undetermined, v}), do: %{"shape" => "undetermined", "value" => v}
  def encode({:error, r}), do: %{"shape" => "error", "reason" => inspect(r)}
  def encode({:transport_error, r}), do: %{"shape" => "transport_error", "reason" => inspect(r)}
  def encode(:pending), do: %{"shape" => "pending"}
  def encode(:none), do: %{"shape" => "none"}
  def encode(other), do: %{"shape" => "other", "value" => inspect(other)}

  def decode(%{"shape" => "ok", "value" => v}), do: {:ok, v}
  def decode(%{"shape" => "undetermined", "value" => v}), do: {:undetermined, v}
  def decode(%{"shape" => "error", "reason" => r}), do: {:error, r}
  def decode(%{"shape" => "transport_error", "reason" => r}), do: {:transport_error, r}
  def decode(%{"shape" => "pending"}), do: :pending
  def decode(%{"shape" => "none"}), do: :none
  def decode(other), do: {:error, {:undecodable_action_result, other}}
end
