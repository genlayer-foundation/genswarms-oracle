defmodule GenswarmsOracle.MixProject do
  use Mix.Project

  @version "0.1.0"

  def project do
    [
      app: :genswarms_oracle,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      source_url: "https://github.com/genlayer-foundation/genswarms-oracle",
      description:
        "Oracle keeper objects for genswarms swarms: creates and resolves Intelligent " <>
          "Oracle v2 contracts on GenLayer with action-keyed idempotency, resolution " <>
          "strategies, an evidence window, claim-aware source preflight and health alerts",
      package: [
        licenses: ["MIT"],
        links: %{"GitHub" => "https://github.com/genlayer-foundation/genswarms-oracle"}
      ],
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # genswarms is a peer dependency supplied by the host: objects implement the
  # `Genswarms.Objects.ObjectHandler` callbacks by convention and deliver messages
  # through an injected `deliver_fn` (default: `ObjectServer.deliver_message/4`,
  # resolved at runtime), so this package does not declare it.
  defp deps do
    [
      dep(
        :genswarms_genlayer,
        "GENSWARMS_GENLAYER_PATH",
        "../genswarms-genlayer",
        "genlayer-foundation/genswarms-genlayer"
      ),
      dep(
        :genswarms_evm,
        "GENSWARMS_EVM_PATH",
        "../genswarms-evm",
        "genlayer-foundation/genswarms-evm"
      ),
      {:jason, "~> 1.4"}
    ]
  end

  # Sibling packages resolve from GitHub. For development against local checkouts, set
  # the env var to an absolute path, or keep the checkouts side by side: a sibling
  # directory that exists is used as a path dependency.
  defp dep(app, env, sibling, github, opts \\ []) do
    sibling = Path.expand(sibling, __DIR__)

    case System.get_env(env) do
      path when path not in [nil, ""] ->
        {app, [path: Path.expand(path)] ++ opts}

      _ ->
        if File.dir?(sibling),
          do: {app, [path: sibling] ++ opts},
          else: {app, [github: github] ++ opts}
    end
  end
end
