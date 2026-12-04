defmodule Genswarms.Oracle.ActionKey do
  @moduledoc """
  Action keys: the idempotency chain's first link (design §5).

    * `gateway_key/2` — `"<action>:<identity>"` or `"<action>:<identity>:submission:<n>"`.
      Sent to GenLayer: it is the `attempt_key` of `resolve_with_attempt` and the base of
      the EVM signer action key. **Byte-identical** to the keys the original keeper used;
      changing the format re-runs completed writes (the contract test pins it).
    * `runner_key/2` — `"<identity>:<action>"` (+ submission suffix). Keys the local
      `Store` action ledger.
    * `tx_key/2` — the EVM signer key for one transaction: the gateway key, plus
      `":tx:<n>"` only when an earlier transaction under the same key failed on chain
      (a reverted attempt leaves its `attempt_key` free, so the on-chain key stays the
      same while a fresh EVM transaction is needed).

  `identity` is the job's `commitment` when set, else its id.
  """

  def gateway_key(job, action), do: key(action, identity(job), submission_attempt(job), :gateway)
  def runner_key(job, action), do: key(action, identity(job), submission_attempt(job), :runner)

  def tx_key(base, 0), do: base
  def tx_key(base, n) when is_integer(n) and n > 0, do: "#{base}:tx:#{n}"

  def identity(job) do
    case Map.get(job, :commitment) do
      c when is_binary(c) and c != "" -> c
      _ -> to_string(job.id)
    end
  end

  @doc "The action whose retry a job in `state` is waiting on (structured logs)."
  def retry_key(%{state: "preparing"} = job), do: gateway_key(job, "prepare_oracle")
  def retry_key(%{state: "anchoring"} = job), do: gateway_key(job, "set_anchor")
  def retry_key(%{state: "resolving"} = job), do: gateway_key(job, "resolve_oracle")
  def retry_key(%{state: "polling"} = job), do: gateway_key(job, "poll_oracle")
  def retry_key(%{state: "waiting_resolution"} = job), do: gateway_key(job, "find_next_event")
  def retry_key(job), do: "#{job.state}:#{job.id}"

  defp key(action, identity, nil, :gateway), do: "#{action}:#{identity}"
  defp key(action, identity, n, :gateway), do: "#{action}:#{identity}:submission:#{n}"
  defp key(action, identity, nil, :runner), do: "#{identity}:#{action}"
  defp key(action, identity, n, :runner), do: "#{identity}:#{action}:submission:#{n}"

  defp submission_attempt(job) do
    case Map.get(job, :submission) do
      %{"attempt" => n} when is_integer(n) -> n
      %{attempt: n} when is_integer(n) -> n
      _ -> nil
    end
  end
end
