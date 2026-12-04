defmodule Genswarms.Oracle.Router do
  @moduledoc """
  The public oracle object. It does no chain work: it assigns each oracle id to a stable
  shard, forwards lifecycle messages to that shard, and forwards only **trusted**
  shard results to the owner (a result is trusted when it comes from the shard that
  owns the id).

  Trust is config, fail closed:

    * `owner` — the only sender of `create`, `ready_ack`, `freeze_ack`,
      `resolution_ack`, `tick`
    * `evidence_sources` — may send `submit_evidence` (default `[owner]`; add a finder
      agent or an intake bridge)
    * `operator_sources` — may send `operator_void` / `operator_cancel_void`
      (default `[]`: admin void is off)
    * `finder` — receives `find_evidence` when an evidence window opens (optional, A11)

  `status` (`{"action":"status","oracle_id":…}`) from the owner or an operator is
  answered directly from the store.
  """

  # genswarms object (ObjectHandler callbacks by convention; genswarms is a peer dep).

  alias Genswarms.Oracle.{Deliver, Job, Shard}

  @owner_actions ~w(create ready_ack freeze_ack resolution_ack submit_evidence)
  @result_actions ~w(oracle_ready freeze resolve create_rejected evidence_window evidence_result void)

  def init(config) do
    config = Map.new(config)
    shard_count = Map.get(config, :shard_count, 4)
    owner = Map.fetch!(config, :owner)

    {:ok,
     %{
       name: Map.get(config, :name, :oracle_router),
       owner: owner,
       store_mod: Map.get(config, :store_mod, Genswarms.Oracle.Store.Memory),
       shard_count: shard_count,
       shard_names:
         Map.get(
           config,
           :shard_names,
           Enum.map(0..(shard_count - 1), &String.to_atom("oracle_shard_#{&1}"))
         ),
       evidence_sources: Enum.map(Map.get(config, :evidence_sources, [owner]), &to_string/1),
       operator_sources: Enum.map(Map.get(config, :operator_sources, []), &to_string/1),
       finder: Map.get(config, :finder),
       deliver_fn: Map.get(config, :deliver_fn) || Deliver.default(Map.get(config, :swarm_name))
     }}
  end

  def interface do
    %{
      "create" => %{
        input: ~s({"action":"create","oracle_id":"m-1","spec":{…}}),
        output: "oracle_ready / create_rejected later"
      },
      "submit_evidence" => %{
        input:
          ~s({"action":"submit_evidence","oracle_id":"m-1","evidence_url":"https://…","submitter":"u1"}),
        output: "evidence_result to the owner"
      },
      "status" => %{input: ~s({"action":"status","oracle_id":"m-1"}), output: "job summary JSON"},
      "operator_void" => %{
        input: ~s({"action":"operator_void","oracle_id":"m-1","reason":"…"}),
        output: "void lane"
      }
    }
  end

  def handle_message(from, content, state) do
    sender = to_string(from)

    case Jason.decode(content) do
      {:ok, %{"action" => action} = msg} ->
        cond do
          shard_sender?(sender, state) -> from_shard(sender, action, msg, state)
          true -> from_outside(sender, action, msg, state)
        end

      _ ->
        {:noreply, state}
    end
  end

  defp from_outside(sender, action, msg, state) do
    owner? = sender == to_string(state.owner)
    operator? = sender in state.operator_sources
    id = normalize_id(msg["oracle_id"])

    cond do
      action == "status" and is_binary(id) and (owner? or operator?) ->
        {:reply, Jason.encode!(%{action: "status", oracle_id: id, job: status(id, state)}), state}

      action == "submit_evidence" and is_binary(id) and sender in state.evidence_sources ->
        route(id, Map.put(msg, "submitter", msg["submitter"] || sender), state)

      action in @owner_actions and action != "submit_evidence" and is_binary(id) and owner? ->
        route(id, msg, state)

      action in ["operator_void", "operator_cancel_void"] and is_binary(id) and operator? ->
        route(id, msg, state)

      action == "tick" and owner? and is_binary(id) ->
        route(id, %{"action" => "tick", "oracle_id" => id}, state)

      action == "tick" and owner? ->
        Enum.each(state.shard_names, &state.deliver_fn.(&1, state.name, ~s({"action":"tick"})))
        {:noreply, state}

      true ->
        {:noreply, state}
    end
  end

  defp from_shard(sender, action, msg, state) do
    id = msg["oracle_id"]

    if is_binary(id) and trusted?(sender, id, msg, state) do
      out = msg |> Map.delete("shard") |> Jason.encode!()

      cond do
        action in @result_actions ->
          state.deliver_fn.(state.owner, state.name, out)

        action == "find_evidence" and state.finder != nil ->
          state.deliver_fn.(state.finder, state.name, out)

        true ->
          :ok
      end
    end

    {:noreply, state}
  end

  defp route(id, msg, state) do
    shard = assigned_shard(id, state)
    shard_name = Enum.at(state.shard_names, shard)
    msg = msg |> Map.put("oracle_id", id) |> Map.put("shard", shard)
    state.deliver_fn.(shard_name, state.name, Jason.encode!(msg))
    {:noreply, state}
  end

  defp trusted?(sender, id, msg, state) do
    shard = assigned_shard(id, state)
    claimed = msg["shard"]

    sender == to_string(Enum.at(state.shard_names, shard)) and
      (is_nil(claimed) or claimed == shard)
  end

  defp shard_sender?(sender, state), do: Enum.any?(state.shard_names, &(to_string(&1) == sender))

  # A persisted job keeps the shard it was opened on, so resharding never orphans it.
  def assigned_shard(id, state) do
    case state.store_mod.load_job(id) do
      %{data: %{"shard" => s}} when is_integer(s) and s < state.shard_count -> s
      _ -> Shard.owner_shard(id, state.shard_count)
    end
  end

  defp status(id, state) do
    case state.store_mod.load_job(id) do
      nil -> %{"id" => id, "found" => false}
      row -> row.id |> Job.from_data(row.state, row.data, nil, 0) |> Job.summary()
    end
  rescue
    _ -> %{"id" => id, "found" => false}
  end

  defp normalize_id(id) when is_binary(id), do: id
  defp normalize_id(id) when is_integer(id), do: Integer.to_string(id)
  defp normalize_id(_), do: nil
end
