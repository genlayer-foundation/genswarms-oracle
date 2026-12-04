defmodule Genswarms.Oracle.Spec do
  @moduledoc """
  The host seam that turns a host's draft into an oracle (design §4 "Seams").

  A spec module validates and normalises a draft, and answers the questions the keeper
  asks about it. The shard stores the **normalised** spec (a JSON map) on the job and
  calls the module named by `spec_mod` (default `Genswarms.Oracle.Spec.Neutral`, the
  neutral oracle spec JSON accepted by the runner's intake API).

  A host with its own draft schema implements this behaviour over it; nothing in the
  keeper reads draft fields directly.
  """

  @type spec :: map()

  @doc "Validate and normalise a draft. Errors are `%{\"field\" => _, \"message\" => _}`."
  @callback normalize(raw :: map(), opts :: keyword()) :: {:ok, spec()} | {:error, [map()]}

  @doc "Strategy module (`Genswarms.Oracle.Strategy.*`)."
  @callback strategy(spec()) :: module()

  @doc "IO kind and constructor keyword arguments for `create_oracle(kind, params)`."
  @callback create_params(spec(), ctx :: map()) :: {:ok, String.t(), map()} | {:error, term()}

  @doc "Resolution date / deadline, unix seconds."
  @callback deadline(spec()) :: {:ok, integer()} | {:error, term()}

  @callback outcomes(spec()) :: [String.t()]

  @doc "Evidence URL for the first automatic attempt (`\"\"` = the oracle's fixed URLs)."
  @callback initial_evidence_url(spec()) :: {:ok, String.t()} | {:error, term()}

  @doc "Domains evidence URLs may come from during the evidence window (`[]` = no window)."
  @callback accepted_domains(spec()) :: [String.t()]

  @doc "The claim a source is judged against (SourceCheck), ≤ 2000 code points."
  @callback claim(spec()) :: String.t()

  @doc "Source URLs to preflight: `[{:domain, d} | {:url, u}]`."
  @callback sources(spec()) :: [{:domain, String.t()} | {:url, String.t()}]

  @callback allow_admin_void?(spec()) :: boolean()

  @doc "`next_event` only: the account whose next post settles the oracle."
  @callback target_handle(spec()) :: String.t() | nil

  @doc "`next_event` only: the evidence value meaning \"no qualifying post by the deadline\"."
  @callback no_event_sentinel(spec()) :: String.t() | nil

  @optional_callbacks target_handle: 1, no_event_sentinel: 1

  @max_claim 2_000

  @doc "Claim text from title, description and rules, bounded like the SourceCheck contract."
  def claim_text(title, description, rules) do
    [title, description, rules |> List.wrap() |> Enum.join(" ")]
    |> Enum.map(&(&1 |> to_string() |> String.trim()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" — ")
    |> String.split(~r/\s+/u, trim: true)
    |> Enum.join(" ")
    |> String.slice(0, @max_claim)
  end
end
