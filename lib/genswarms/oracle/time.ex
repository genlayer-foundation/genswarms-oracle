defmodule Genswarms.Oracle.Time do
  @moduledoc """
  Resolution-date parsing, matching the Intelligent Oracle v2 contract rule: a bare
  `YYYY-MM-DD` means 00:00 UTC that day; a datetime without a zone is UTC; a datetime
  with an offset is normalised to UTC.
  """

  @date_only ~r/^\d{4}-\d{2}-\d{2}$/

  @doc "`{:ok, %DateTime{}}` | `{:error, :bad_deadline}`."
  def parse(value) when is_binary(value) do
    value = String.trim(value)

    cond do
      value == "" ->
        {:error, :bad_deadline}

      Regex.match?(@date_only, value) ->
        with {:ok, date} <- Date.from_iso8601(value),
             {:ok, dt} <- DateTime.new(date, ~T[00:00:00], "Etc/UTC") do
          {:ok, dt}
        else
          _ -> {:error, :bad_deadline}
        end

      true ->
        case DateTime.from_iso8601(value) do
          {:ok, dt, _offset} ->
            {:ok, dt}

          {:error, :missing_offset} ->
            case NaiveDateTime.from_iso8601(value) do
              {:ok, naive} -> {:ok, DateTime.from_naive!(naive, "Etc/UTC")}
              _ -> {:error, :bad_deadline}
            end

          {:error, _} ->
            {:error, :bad_deadline}
        end
    end
  end

  def parse(_value), do: {:error, :bad_deadline}

  @doc "Unix seconds. `{:ok, integer}` | `{:error, :bad_deadline}`."
  def unix(value) do
    case parse(value) do
      {:ok, dt} -> {:ok, DateTime.to_unix(dt)}
      error -> error
    end
  end

  @doc "ISO 8601 (UTC, seconds) for unix seconds; `nil` passes through."
  def iso(nil), do: nil
  def iso(unix) when is_integer(unix), do: unix |> DateTime.from_unix!() |> DateTime.to_iso8601()
end
