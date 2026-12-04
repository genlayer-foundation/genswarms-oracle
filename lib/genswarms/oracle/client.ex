defmodule Genswarms.Oracle.Client do
  @moduledoc """
  The GenLayer transport the oracle objects use. Thin on purpose: writes, transaction
  status and reads. Contract semantics live in `Genswarms.Oracle.IntelligentOracle`.

    * `Genswarms.Oracle.Client.GenLayer` — the real one, over `Genswarms.GenLayer.Client`
      (EVM signer with a durable action-key ledger underneath).
    * `Genswarms.Oracle.Client.Mock` — an in-memory model of the factory, the IO v2
      oracle kinds and SourceCheck for development and tests. **Refused in prod**
      (objects started with `mode: :prod` refuse a client whose `mode/1` is `:mock`).

  `ctx` is whatever the implementation needs (a struct, a pid), built by the host and
  passed in object config as `client_ctx`.

  `write/6` must be idempotent per `action_key`: the same key returns the same tx id and
  never submits a second transaction.
  """

  @type ctx :: term()
  @type tx_status :: %{
          status: atom(),
          decided: boolean(),
          final: boolean(),
          successful: boolean(),
          execution_result: atom() | nil
        }

  @callback mode(ctx) :: :live | :mock
  @doc "The sender address (it becomes the oracle owner on create)."
  @callback address(ctx) :: String.t()
  @callback write(
              ctx,
              action_key :: String.t(),
              to :: String.t(),
              method :: String.t(),
              args :: list(),
              opts :: keyword()
            ) :: {:ok, %{tx_id: String.t()}} | {:error, term()}
  @callback tx_status(ctx, tx_id :: String.t()) :: {:ok, tx_status()} | {:error, term()}
  @callback read(ctx, to :: String.t(), method :: String.t(), args :: list()) ::
              {:ok, term()} | {:error, term()}
  @callback deploy(
              ctx,
              action_key :: String.t(),
              code :: binary(),
              args :: list(),
              opts :: keyword()
            ) ::
              {:ok, %{tx_id: String.t(), contract_address: String.t() | nil}} | {:error, term()}
  @doc "Cheap liveness probe for the health object."
  @callback health(ctx) :: :ok | {:error, term()}

  @optional_callbacks deploy: 5, health: 1
end
