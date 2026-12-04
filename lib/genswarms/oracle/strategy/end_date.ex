defmodule Genswarms.Oracle.Strategy.EndDate do
  @moduledoc """
  Resolve at the resolution date from the oracle's sources (kind `web`).

  At the date it resolves with the spec's initial evidence URL (`""` for fixed URLs,
  the first domain's homepage for domain oracles). An UNDETERMINED or `Error` attempt
  opens the evidence window when the oracle accepts evidence URLs and the window is
  still open; otherwise it is a refund.
  """
  @behaviour Genswarms.Oracle.Strategy

  alias Genswarms.Oracle.{EvidenceWindow, Strategy}

  @impl true
  def needs_anchor?(_job), do: false

  @impl true
  def waiting_resolution(job, ctx, now_ms) do
    case Strategy.deadline_ms(ctx.spec_mod, job.spec) do
      {:ok, at} when now_ms < at -> {:schedule, at}
      _ -> resolve_now(job, ctx)
    end
  end

  defp resolve_now(job, ctx) do
    case ctx.spec_mod.initial_evidence_url(job.spec) do
      {:ok, url} ->
        {:evidence_ready, url, %{"kind" => "end_date"}}

      {:error, reason} ->
        {:refund, "missing evidence: #{inspect(reason)}", %{"error" => inspect(reason)}}
    end
  end

  @impl true
  def on_undetermined(job, ctx, now_ms) do
    domains = ctx.spec_mod.accepted_domains(job.spec)

    deadline =
      case job.window do
        %{"deadline_at" => d} when is_integer(d) ->
          d

        _ ->
          case ctx.spec_mod.deadline(job.spec) do
            {:ok, at} -> EvidenceWindow.deadline(at, ctx.evidence_window)
            _ -> nil
          end
      end

    if EvidenceWindow.should_open?(domains, deadline, div(now_ms, 1000), ctx.evidence_window),
      do: :open_window,
      else: {:refund, "oracle undetermined"}
  end
end
