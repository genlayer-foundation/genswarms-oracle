defmodule Genswarms.Oracle.SourceBlocklist do
  @moduledoc """
  Source-domain deny-list (A17). Entries are bare domains; a listed root blocks itself
  and every subdomain: `example.com` blocks `example.com` and `news.example.com`, but
  not `badexample.com` or `example.com.evil.test`.

  **Nothing is denied by default.** The host supplies the list (`source_blocklist:
  [...]` or `source_blocklist_path: "file"`, one domain per line, `#` comments). A
  domain that is not a valid public host name (`localhost`, `*.local`, IP literals,
  single labels) is never "allowed", even with the list disabled.
  """

  defstruct enabled?: false, domains: MapSet.new(), ordered: []

  @type t :: %__MODULE__{
          enabled?: boolean(),
          domains: MapSet.t(String.t()),
          ordered: [String.t()]
        }

  def disabled, do: %__MODULE__{}

  @doc """
  Build from config. Accepts a prebuilt struct, a map/keyword with `:source_blocklist`
  (struct or list of domains) or `:source_blocklist_path`. Anything else is disabled.
  """
  # The struct clause must come before is_map/1: structs are maps, and swallowing a
  # prebuilt list into disabled() would fail OPEN on an egress primitive.
  def from_config!(%__MODULE__{} = blocklist), do: blocklist

  def from_config!(config) when is_map(config) do
    cond do
      match?(%__MODULE__{}, Map.get(config, :source_blocklist)) ->
        Map.fetch!(config, :source_blocklist)

      is_list(Map.get(config, :source_blocklist)) ->
        from_domains(Map.fetch!(config, :source_blocklist))

      is_binary(Map.get(config, :source_blocklist_path)) and
          Map.get(config, :source_blocklist_path) != "" ->
        from_file!(Map.fetch!(config, :source_blocklist_path))

      true ->
        disabled()
    end
  end

  def from_config!(opts) when is_list(opts), do: opts |> Map.new() |> from_config!()
  def from_config!(_), do: disabled()

  def from_file!(path) when is_binary(path) do
    path
    |> File.stream!(:line, [])
    |> Enum.to_list()
    |> from_domains()
  end

  def from_domains(domains) when is_list(domains) do
    ordered =
      domains
      |> Enum.map(&normalize_domain/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    %__MODULE__{enabled?: true, domains: MapSet.new(ordered), ordered: ordered}
  end

  def from_domains(_), do: disabled()

  def enabled?(%__MODULE__{enabled?: enabled?}), do: enabled?
  def enabled?(_), do: false

  @doc "True for a valid public domain that no entry blocks."
  def allowed?(%__MODULE__{} = blocklist, domain) do
    normalize_domain(domain) != "" and matching_domain(blocklist, domain) == nil
  end

  def allowed?(domain, %__MODULE__{} = blocklist), do: allowed?(blocklist, domain)

  def blocked?(%__MODULE__{} = blocklist, domain),
    do: match?({:blocked, _}, lookup(blocklist, domain))

  @doc "`:allowed` | `{:blocked, matched_root}` | `:invalid`."
  def lookup(%__MODULE__{} = blocklist, domain) do
    case normalize_domain(domain) do
      "" ->
        :invalid

      _ ->
        case matching_domain(blocklist, domain) do
          nil -> :allowed
          matched -> {:blocked, matched}
        end
    end
  end

  def list(%__MODULE__{} = blocklist, opts \\ []) do
    query = opts |> Keyword.get(:query, "") |> to_string() |> String.downcase() |> String.trim()
    limit = opts |> Keyword.get(:limit, 25) |> clamp_limit()

    blocklist.ordered
    |> Enum.filter(fn domain -> query == "" or String.contains?(domain, query) end)
    |> Enum.take(limit)
  end

  def count(%__MODULE__{} = blocklist), do: length(blocklist.ordered)

  @doc "Lower-case host part of a domain or URL; `\"\"` when it is not a public host name."
  def normalize_domain(nil), do: ""

  def normalize_domain(domain) do
    domain
    |> to_string()
    |> String.replace(~r/#.*$/, "")
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r{^[a-z][a-z0-9+.-]*://}i, "")
    |> String.trim_leading("*.")
    |> String.split(~r/[\/?#]/, parts: 2)
    |> hd()
    |> String.split(":", parts: 2)
    |> hd()
    |> String.trim(".")
    |> valid_domain_or_empty()
  end

  defp matching_domain(%__MODULE__{domains: domains, ordered: ordered}, domain) do
    host = normalize_domain(domain)

    cond do
      host == "" -> nil
      MapSet.member?(domains, host) -> host
      true -> Enum.find(ordered, fn root -> String.ends_with?(host, "." <> root) end)
    end
  end

  defp valid_domain_or_empty(""), do: ""

  defp valid_domain_or_empty(domain) do
    labels = String.split(domain, ".")

    cond do
      domain in ["localhost", "localhost.localdomain"] -> ""
      String.ends_with?(domain, ".localhost") or String.ends_with?(domain, ".local") -> ""
      ip_literal?(domain) -> ""
      length(labels) >= 2 and Enum.all?(labels, &valid_label?/1) -> domain
      true -> ""
    end
  end

  defp ip_literal?(domain),
    do: match?({:ok, _}, domain |> String.to_charlist() |> :inet.parse_address())

  defp valid_label?(""), do: false

  defp valid_label?(label),
    do: byte_size(label) <= 63 and Regex.match?(~r/^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/, label)

  defp clamp_limit(value) do
    n =
      cond do
        is_integer(value) -> value
        is_binary(value) -> parse_int(Integer.parse(value), 25)
        true -> 25
      end

    n |> max(1) |> min(100)
  end

  defp parse_int({n, ""}, _default), do: n
  defp parse_int(_, default), do: default
end
