defmodule Genswarms.Oracle.Client.GenLayer do
  @moduledoc """
  `Genswarms.Oracle.Client` over `Genswarms.GenLayer.Client` (genswarms-genlayer).

      net = Genswarms.GenLayer.Network.profile(:bradbury, genlayer_rpc: node_rpc)
      chain = Genswarms.Evm.Chain.new(rpc: net.chain_rpc, chain_id: net.chain_id, signer: signer)
      ctx = Genswarms.Oracle.Client.GenLayer.new(network: net, chain: chain,
              create_message_fees: 0)

  Writes go through the EVM signer (one `addTransaction` per action key, across
  restarts). Reads use `gen_call` on the GenLayer node RPC (`network.genlayer_rpc`;
  the public chain RPC does not serve it). Status uses plain `eth_call`.

  ## Funding the child deploy

  `create_oracle` emits a child deploy message. On fee-policy networks (Bradbury
  Phase 3) the create transaction must fund it, or it finishes with an error
  (`FINISHED_WITH_ERROR`, nothing registered). With `create_message_fees: wei` this
  client adds a `totalMessageFees` pool to the create transaction's fee distribution
  (genlayer-js's shared pool: no explicit allocations).

  To fund the message with an explicit allocation instead, pass it per method:
  `write_opts: %{"create_oracle" => [message_allocations: [...]]}` (see
  `Genswarms.GenLayer.MessageAllocation`). The pool is then not added; the allocations
  set `totalMessageFees`.

  Verified on Bradbury 2026-12-04: GenVM charges the deploy message the fee value of its
  default parameters (300/300 time units, 1 GEN execution budget, one rotation), which was
  `2000000000000008470` wei (`estimateTransactionFees` of those parameters). A pool of that
  size made `create_oracle` finish with a return and emit the deploy (runner tx
  `0x06581f67…5490`). Bradbury's `estimateTransactionFeesForWrite` does not size it (its
  `gen_call` reports no fee accounting). Default 0.
  """

  @behaviour Genswarms.Oracle.Client

  alias Genswarms.GenLayer.Client, as: GL
  alias Genswarms.GenLayer.Network

  defstruct [:gl, :address, create_message_fees: 0, write_opts: %{}]

  @doc """
  Options: `network:` (`%Network{}` or `:bradbury | :clarke`), `chain:`
  (`%Genswarms.Evm.Chain{}`, omit for read-only), `genlayer_rpc:`, `chain_rpc:`
  (profile overrides), `create_message_fees:` (wei), `write_opts:` (per-method keyword
  lists passed to `Genswarms.GenLayer.Client.write/6`, e.g. explicit `fees:`).
  """
  def new(opts) do
    net =
      case Keyword.fetch!(opts, :network) do
        %Network{} = n ->
          n

        name when is_atom(name) ->
          overrides =
            Keyword.take(opts, [:genlayer_rpc, :chain_rpc]) |> Enum.reject(&is_nil(elem(&1, 1)))

          Network.profile(name, overrides)
      end

    chain = Keyword.get(opts, :chain)
    gl = GL.new(net, chain: chain)

    %__MODULE__{
      gl: gl,
      address: Keyword.get(opts, :address) || (chain && chain.sender),
      create_message_fees: Keyword.get(opts, :create_message_fees, 0),
      write_opts: Keyword.get(opts, :write_opts, %{})
    }
  end

  @impl true
  def mode(_ctx), do: :live

  @impl true
  def address(%__MODULE__{address: a}), do: a

  @impl true
  def write(%__MODULE__{} = c, action_key, to, method, args, opts \\ []) do
    opts = Keyword.merge(method_opts(c, method), opts)

    case GL.write(c.gl, action_key, to, method, args, opts) do
      {:ok, %{tx_id: id}} -> {:ok, %{tx_id: id}}
      {:error, _} = e -> e
    end
  end

  @doc false
  def method_opts(c, "create_oracle") do
    base = Map.get(c.write_opts, "create_oracle", [])

    if c.create_message_fees > 0 and not Keyword.has_key?(base, :fees) and
         Keyword.get(base, :message_allocations, []) == [] do
      fee_opts = Keyword.get(base, :fee_opts, [])

      Keyword.put(
        base,
        :fee_opts,
        Keyword.put(fee_opts, :total_message_fees, c.create_message_fees)
      )
    else
      base
    end
  end

  def method_opts(c, method), do: Map.get(c.write_opts, method, [])

  @impl true
  def tx_status(%__MODULE__{gl: gl}, tx_id) do
    case GL.status(gl, tx_id) do
      {:ok, s} ->
        {:ok,
         %{
           status: s.status,
           decided: Genswarms.GenLayer.Status.decided?(s.status),
           final: Genswarms.GenLayer.Status.final?(s.status),
           successful: s.successful,
           execution_result: s.execution_result
         }}

      {:error, _} = e ->
        e
    end
  end

  @impl true
  def read(%__MODULE__{gl: gl}, to, method, args), do: GL.read(gl, to, method, args)

  @impl true
  def deploy(%__MODULE__{gl: gl}, action_key, code, args, opts),
    do: GL.deploy(gl, action_key, code, args, opts)

  @impl true
  def health(%__MODULE__{gl: gl}) do
    _ = Genswarms.Evm.Rpc.block_number(gl.network.chain_rpc)
    :ok
  rescue
    e -> {:error, {:chain_rpc_unreachable, Exception.message(e)}}
  end
end
