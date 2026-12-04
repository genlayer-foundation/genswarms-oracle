defmodule Mix.Tasks.Genswarms.Oracle.DeployFactory do
  @shortdoc "Deploy the Intelligent Oracle v2 factory and add its kinds (S17)"
  @moduledoc """
  Deploy `IntelligentOracleFactory.py` empty, then `add_kind` each kind in its own
  transaction (a factory plus every kind exceeds the 131072-hex-char calldata cap),
  then smoke-read `get_kinds()`.

      mix genswarms.oracle.deploy_factory --code-dir ../intelligent-oracle/intelligent-contracts/dist \\
        [--network bradbury] [--kinds web,tweet_proxy] [--dry-run]

  Env: `ORACLE_SIGNER` / `ORACLE_PRIVATE_KEY` (dev key; use a throwaway testnet key,
  never a production or Foundation key), `GENLAYER_CHAIN_RPC`, `GENLAYER_NODE_RPC`
  (reads). The signer ledger is in memory: re-running deploys again.
  """
  use Mix.Task

  alias Genswarms.Oracle.Client.GenLayer, as: C

  @kind_files %{
    "web" => "IntelligentOracleWeb.py",
    "tweet_proxy" => "IntelligentOracleTweetProxy.py"
  }

  @impl true
  def run(argv) do
    {opts, _, _} =
      OptionParser.parse(argv,
        strict: [code_dir: :string, network: :string, kinds: :string, dry_run: :boolean]
      )

    dir = opts[:code_dir] || Mix.raise("--code-dir is required (the IO v2 dist/ directory)")
    kinds = (opts[:kinds] || "web,tweet_proxy") |> String.split(",", trim: true)
    factory_code = File.read!(Path.join(dir, "IntelligentOracleFactory.py"))
    kind_codes = Map.new(kinds, &{&1, File.read!(Path.join(dir, Map.fetch!(@kind_files, &1)))})

    Enum.each([{"factory", factory_code} | Map.to_list(kind_codes)], fn {k, code} ->
      hex = byte_size(code) * 2

      Mix.shell().info(
        "#{k}: #{byte_size(code)} bytes (#{hex} hex chars#{if hex > 131_072, do: " — OVER the 131072 cap", else: ""})"
      )
    end)

    if opts[:dry_run] do
      Mix.shell().info("dry run: nothing sent")
    else
      Mix.Task.run("app.start")
      network = String.to_atom(opts[:network] || "bradbury")
      {:ok, key} = Genswarms.Evm.Key.load(mode: :dev, prefix: "ORACLE")
      Genswarms.Evm.Store.Memory.ensure_started()

      net =
        Genswarms.GenLayer.Network.profile(
          network,
          Enum.reject(
            [
              chain_rpc: System.get_env("GENLAYER_CHAIN_RPC"),
              genlayer_rpc: System.get_env("GENLAYER_NODE_RPC")
            ],
            &is_nil(elem(&1, 1))
          )
        )

      {:ok, signer} =
        Genswarms.Evm.Signer.start_link(
          rpc: net.chain_rpc,
          chain_id: net.chain_id,
          key: key,
          store_mod: Genswarms.Evm.Store.Memory
        )

      chain =
        Genswarms.Evm.Chain.new(rpc: net.chain_rpc, chain_id: net.chain_id, signer: signer)

      ctx = C.new(network: net, chain: chain)
      run_id = System.os_time(:second)

      {:ok, %{tx_id: tx, contract_address: addr}} =
        C.deploy(ctx, "deploy_factory:#{run_id}", factory_code, [], [])

      Mix.shell().info("factory deploy tx #{tx} → #{inspect(addr)}")
      await!(ctx, tx)

      Enum.each(kind_codes, fn {kind, code} ->
        {:ok, %{tx_id: ktx}} =
          C.write(ctx, "add_kind:#{kind}:#{run_id}", addr, "add_kind", [kind, code])

        Mix.shell().info("add_kind #{kind} tx #{ktx}")
        await!(ctx, ktx)
      end)

      case C.read(ctx, addr, "get_kinds", []) do
        {:ok, ks} ->
          Mix.shell().info("smoke: get_kinds() = #{inspect(ks)}; set ORACLE_FACTORY=#{addr}")

        {:error, r} ->
          Mix.shell().error("smoke read failed (needs GENLAYER_NODE_RPC): #{inspect(r)}")
      end
    end
  end

  defp await!(ctx, tx, n \\ 600) do
    case C.tx_status(ctx, tx) do
      {:ok, %{final: true, successful: true}} ->
        :ok

      {:ok, %{final: true} = s} ->
        Mix.raise("tx #{tx} failed: #{inspect(s)}")

      _ when n > 0 ->
        Process.sleep(3_000)
        await!(ctx, tx, n - 1)

      other ->
        Mix.raise("tx #{tx} not finalized: #{inspect(other)}")
    end
  end
end
