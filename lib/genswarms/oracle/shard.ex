defmodule Genswarms.Oracle.Shard do
  @moduledoc """
  Sharded oracle keeper. A shard owns a stable partition of oracle ids
  (`:erlang.phash2(id, shard_count)`), performs bounded GenLayer work for due jobs only
  (one task per job, `max_concurrency` per shard), persists every transition, and
  sends results to its router. It accepts messages from the router only.

  ## Messages in (from the router)

  | action | fields | effect |
  |---|---|---|
  | `create` | `oracle_id`, `spec`, `commitment?`, `meta?` | validate the spec, open a job |
  | `ready_ack` | `oracle_id` | owner has seen `oracle_ready` |
  | `freeze_ack` | `oracle_id`, `nonce` | owner froze; resolution may start |
  | `resolution_ack` | `oracle_id` | owner applied the `resolve` result |
  | `submit_evidence` | `oracle_id`, `evidence_url`, `submitter` | evidence-window submission |
  | `operator_void` / `operator_cancel_void` | `oracle_id`, `reason` | admin void lane (S14) |
  | `status` | `oracle_id` | reply with the job summary |
  | `tick` | `oracle_id?` | advance due work now |

  ## Messages out (to the router, which forwards to the owner)

  `oracle_ready`, `freeze`, `resolve`, `create_rejected`, `evidence_window`,
  `evidence_result`, `void`, and `find_evidence` (forwarded to the finder). `oracle_ready`,
  `freeze` and `resolve` are **at least once**: re-sent with capped backoff until acked
  (never dropped, never terminal on a lost message). With `owner_acks: false` they are
  sent once and the job moves on.

  ## Expiring a refunded oracle

  A `refund` decided off chain (evidence window closed, no event, source down) leaves
  the oracle `Active` on chain. When the oracle has a refund window
  (`refund_after_seconds > 0`) the keeper sends `expire()` once
  `resolution_date + refund_after_seconds` has passed (idempotent action key
  `expire_oracle:<identity>`), and treats an oracle that is already `Void` or `Resolved`
  as done. The job stays live in `expiring` after the owner's ack until then. Without a
  refund window it emits `expire_unavailable` to the notify sinks instead.

  See the README for every config key.
  """

  # genswarms object (ObjectHandler callbacks by convention; genswarms is a peer dep).
  require Logger

  alias Genswarms.Oracle.{
    ActionKey,
    ActionRunner,
    Deliver,
    EvidenceWindow,
    IntelligentOracle,
    Job,
    Notify,
    SourceBlocklist,
    UrlGate
  }

  @max_delivery_resends 8
  @max_timer_delay_ms 30 * 24 * 60 * 60 * 1_000

  # ── init ─────────────────────────────────────────────────────────────────────

  def init(config) do
    config = Map.new(config)
    shard = Map.fetch!(config, :shard)
    shard_count = Map.fetch!(config, :shard_count)
    store = Map.get(config, :store_mod, Genswarms.Oracle.Store.Memory)
    client = Map.fetch!(config, :client_mod)
    ctx = Map.get(config, :client_ctx)
    mode = Map.get(config, :mode, :dev)

    with :ok <- check_mode(mode, client, ctx, store, config) do
      now_ms_fn = Map.get(config, :now_ms_fn, fn -> System.os_time(:millisecond) end)
      name = Map.get(config, :name, String.to_atom("oracle_shard_#{shard}"))

      jobs =
        store.load_jobs(Job.live_states())
        |> Enum.filter(fn %{id: id, data: d} ->
          stored = d["shard"]
          stored == shard or (is_nil(stored) and owner_shard(id, shard_count) == shard)
        end)
        |> Enum.flat_map(fn %{id: id, state: st, data: d} ->
          try do
            [{id, Job.from_data(id, st, d, shard, now_ms_fn.())}]
          rescue
            e in ArgumentError ->
              Logger.error("[#{name}] skipped persisted job #{id}: #{Exception.message(e)}")
              []
          end
        end)
        |> Map.new()

      if jobs != %{}, do: Logger.info("[#{name}] reloaded #{map_size(jobs)} job(s)")

      state = %{
        name: name,
        swarm_name: Map.get(config, :swarm_name),
        router: Map.get(config, :router, :oracle_router),
        shard: shard,
        shard_count: shard_count,
        store_mod: store,
        client_mod: client,
        client_ctx: ctx,
        spec_mod: Map.get(config, :spec_mod, Genswarms.Oracle.Spec.Neutral),
        spec_opts: Map.get(config, :spec_opts, []),
        factory: Map.get(config, :factory),
        mode: mode,
        freeze: Map.get(config, :freeze, :required),
        owner_acks: Map.get(config, :owner_acks, true),
        evidence_window: EvidenceWindow.config(Map.get(config, :evidence_window)),
        readers: Map.get(config, :readers, %{}),
        evidence_proxy: Map.get(config, :evidence_proxy),
        finder: Map.get(config, :finder),
        notify: Map.get(config, :notify),
        blocklist: SourceBlocklist.from_config!(config),
        resolver: Map.get(config, :resolver, &UrlGate.resolve_host/1),
        now_ms_fn: now_ms_fn,
        auto_tick: Map.get(config, :auto_tick, true),
        poll_interval_ms: Map.get(config, :poll_interval_ms, 5_000),
        grace_sec: Map.get(config, :grace_sec, 6 * 60 * 60),
        async?: Map.get(config, :async?, true),
        max_concurrency: Map.get(config, :max_concurrency, 64),
        min_backoff_ms: Map.get(config, :min_backoff_ms, 1_000),
        max_backoff_ms: Map.get(config, :max_backoff_ms, 300_000),
        max_tx_tries: Map.get(config, :max_tx_tries, 6),
        deliver_fn: Map.get(config, :deliver_fn) || Deliver.default(Map.get(config, :swarm_name)),
        jobs: jobs,
        tasks: %{},
        timer_ref: nil,
        timer_at: nil
      }

      {:ok, maybe_schedule_tick(state)}
    end
  end

  # Fail closed: a mock client, an in-memory store or a missing factory never back a
  # production keeper.
  defp check_mode(:prod, client, ctx, store, config) do
    cond do
      client.mode(ctx) == :mock ->
        {:error, :mock_client_refused_in_prod}

      store == Genswarms.Oracle.Store.Memory and not Map.get(config, :allow_ephemeral, false) ->
        {:error, :ephemeral_store_refused_in_prod}

      Map.get(config, :factory) in [nil, ""] ->
        {:error, :factory_not_configured}

      true ->
        :ok
    end
  end

  defp check_mode(_mode, _client, _ctx, _store, _config), do: :ok

  def interface do
    %{
      "create" => %{
        input: ~s({"action":"create","oracle_id":"m-1","spec":{…}}),
        output: "opens a job"
      },
      "ready_ack" => %{input: ~s({"action":"ready_ack","oracle_id":"m-1"}), output: "none"},
      "freeze_ack" => %{
        input: ~s({"action":"freeze_ack","oracle_id":"m-1","nonce":"…"}),
        output: "none"
      },
      "resolution_ack" => %{
        input: ~s({"action":"resolution_ack","oracle_id":"m-1"}),
        output: "none"
      },
      "submit_evidence" => %{
        input:
          ~s({"action":"submit_evidence","oracle_id":"m-1","evidence_url":"https://…","submitter":"u1"}),
        output: "evidence_result to the owner"
      },
      "operator_void" => %{
        input: ~s({"action":"operator_void","oracle_id":"m-1","reason":"…"}),
        output: "void lane"
      },
      "operator_cancel_void" => %{
        input: ~s({"action":"operator_cancel_void","oracle_id":"m-1"}),
        output: "void lane"
      },
      "status" => %{input: ~s({"action":"status","oracle_id":"m-1"}), output: "job summary JSON"},
      "tick" => %{input: ~s({"action":"tick"}), output: "advances due work"}
    }
  end

  def handle_message(from, content, state) do
    if to_string(from) == to_string(state.router),
      do: dispatch(content, state),
      else: {:noreply, state}
  end

  defp dispatch(content, state) do
    case Jason.decode(content) do
      {:ok, %{"action" => "create", "oracle_id" => id} = m} when is_binary(id) ->
        {:noreply, open(id, m, state) |> maybe_schedule_tick()}

      {:ok, %{"action" => "ready_ack", "oracle_id" => id}} ->
        {:noreply, ready_ack(id, state) |> maybe_schedule_tick()}

      {:ok, %{"action" => "freeze_ack", "oracle_id" => id, "nonce" => n}} when is_binary(n) ->
        {:noreply, freeze_ack(id, n, state) |> maybe_schedule_tick()}

      {:ok, %{"action" => "resolution_ack", "oracle_id" => id}} ->
        {:noreply, resolution_ack(id, state)}

      {:ok, %{"action" => "submit_evidence", "oracle_id" => id, "evidence_url" => url} = m}
      when is_binary(url) ->
        {:noreply, submit_evidence(id, url, m["submitter"], state) |> maybe_schedule_tick()}

      {:ok, %{"action" => "operator_void", "oracle_id" => id} = m} ->
        {:noreply, operator_void(id, m["reason"], state) |> maybe_schedule_tick()}

      {:ok, %{"action" => "operator_cancel_void", "oracle_id" => id}} ->
        {:noreply, operator_cancel_void(id, state) |> maybe_schedule_tick()}

      {:ok, %{"action" => "status", "oracle_id" => id}} ->
        summary =
          case Map.get(state.jobs, id) do
            nil ->
              case state.store_mod.load_job(id) do
                nil ->
                  %{"id" => id, "found" => false}

                row ->
                  row.id |> Job.from_data(row.state, row.data, state.shard, 0) |> Job.summary()
              end

            job ->
              Job.summary(job)
          end

        {:reply, Jason.encode!(%{action: "status", oracle_id: id, job: summary}), state}

      {:ok, %{"action" => "tick", "oracle_id" => id}} ->
        {:noreply, do_tick(state, only: id) |> maybe_schedule_tick()}

      {:ok, %{"action" => "tick"}} ->
        {:noreply, do_tick(state) |> maybe_schedule_tick()}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(:tick, state) do
    {:noreply, %{state | timer_ref: nil, timer_at: nil} |> do_tick() |> maybe_schedule_tick()}
  end

  def handle_info({ref, {:oracle_step, id, lane, result}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    state = %{state | tasks: Map.delete(state.tasks, ref)}
    {:noreply, safe_apply(id, lane, result, state) |> maybe_schedule_tick()}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) when is_reference(ref) do
    {entry, tasks} = Map.pop(state.tasks, ref)
    state = %{state | tasks: tasks}

    state =
      case entry do
        {id, _lane} ->
          Logger.warning("[#{state.name}] job #{id} task failed: #{inspect(reason)}")
          touch_error(id, inspect(reason), state)

        _ ->
          state
      end

    {:noreply, maybe_schedule_tick(state)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  def owner_shard(id, shard_count) when shard_count > 0, do: :erlang.phash2(id, shard_count)

  # ── inbound transitions ──────────────────────────────────────────────────────

  defp open(id, msg, state) do
    cond do
      owner_shard(id, state.shard_count) != state.shard ->
        state

      Map.has_key?(state.jobs, id) ->
        state

      state.store_mod.load_job(id) != nil ->
        # A terminal job is never reopened by a duplicate create.
        send_out(state, %{
          action: "create_rejected",
          oracle_id: id,
          errors: [%{field: "id", message: "already exists"}]
        })

        state

      true ->
        case state.spec_mod.normalize(Map.put(msg["spec"] || %{}, "id", id), state.spec_opts) do
          {:ok, spec} ->
            now = now_ms(state)

            job =
              Job.new(id, state.shard, spec, now, %{
                commitment: msg["commitment"],
                owner_meta: msg["meta"]
              })

            event(state, :oracle_job_opened, :info, %{oracle_id: id, kind: spec["kind"]})
            put_job(state, job)

          {:error, errors} ->
            send_out(state, %{action: "create_rejected", oracle_id: id, errors: errors})
            event(state, :oracle_create_rejected, :warning, %{oracle_id: id, errors: errors})
            state
        end
    end
  end

  defp ready_ack(id, state) do
    case Map.get(state.jobs, id) do
      %{state: "waiting_ready_ack"} = job ->
        now = now_ms(state)

        put_job(state, %{
          job
          | state: "waiting_resolution",
            attempt: 0,
            next_check_at: now,
            last_transition_at: now,
            last_status: "ready_acked"
        })

      _ ->
        state
    end
  end

  defp freeze_ack(id, nonce, state) do
    case Map.get(state.jobs, id) do
      %{state: "waiting_freeze", freeze_nonce: ^nonce} = job ->
        now = now_ms(state)

        case put_job_checked(state, %{
               job
               | state: "resolving",
                 attempt: 0,
                 tx: nil,
                 next_check_at: now,
                 last_status: "freeze_acked",
                 last_transition_at: now
             }) do
          {:ok, state} -> state
          {:error, state} -> state
        end

      _ ->
        state
    end
  end

  defp resolution_ack(id, state) do
    case Map.get(state.jobs, id) do
      %{state: "awaiting_ack"} = job ->
        put_job(state, %{
          job
          | state: settled_state(job),
            next_check_at: nil,
            last_status: "acked"
        })
        |> drop_terminal(id)

      _ ->
        state
    end
  end

  defp submit_evidence(id, url, submitter, state) do
    now = now_ms(state)
    now_s = div(now, 1000)

    case Map.get(state.jobs, id) do
      %{state: "evidence_window", window: window} = job when is_map(window) ->
        domains = state.spec_mod.accepted_domains(job.spec)

        gate = fn u ->
          UrlGate.gate_url(u, state.resolver, blocklist: state.blocklist, subject: "evidence_url")
        end

        case EvidenceWindow.submit_plan(
               window,
               url,
               submitter,
               now_s,
               state.evidence_window,
               domains,
               gate
             ) do
          {:accept, window, attempt} ->
            send_out(state, %{
              action: "evidence_result",
              oracle_id: id,
              accepted: true,
              attempt: attempt,
              submitter: submitter,
              evidence_url: url
            })

            event(state, :evidence_accepted, :info, %{
              oracle_id: id,
              attempt: attempt,
              submitter: submitter
            })

            job = %{
              job
              | window: window,
                submission: %{"attempt" => attempt, "submitter" => submitter},
                evidence_url: url,
                evidence: %{"kind" => "submission", "submitter" => submitter},
                tx: nil
            }

            to_resolution(job, "#{id}:freeze:submission:#{attempt}", state)

          {:reject, code, message} ->
            send_out(state, %{
              action: "evidence_result",
              oracle_id: id,
              accepted: false,
              code: code,
              reason: message,
              submitter: submitter,
              evidence_url: url
            })

            state
        end

      %{} ->
        send_out(state, %{
          action: "evidence_result",
          oracle_id: id,
          accepted: false,
          code: "window_not_open",
          reason: "This oracle is not accepting evidence now.",
          submitter: submitter,
          evidence_url: url
        })

        state

      nil ->
        send_out(state, %{
          action: "evidence_result",
          oracle_id: id,
          accepted: false,
          code: "unknown_oracle",
          reason: "Unknown or finished oracle.",
          submitter: submitter,
          evidence_url: url
        })

        state
    end
  end

  defp operator_void(id, reason, state) do
    reason = reason |> to_string() |> String.trim()

    case Map.get(state.jobs, id) do
      nil ->
        void_refused(state, id, "unknown or finished oracle")

      job ->
        cond do
          not state.spec_mod.allow_admin_void?(job.spec) ->
            void_refused(state, id, "the oracle was not created with allow_admin_void")

          job.oracle_address == nil ->
            void_refused(state, id, "the oracle is not deployed yet")

          job.state == "awaiting_ack" ->
            void_refused(state, id, "the oracle already has a final result")

          reason == "" or String.length(reason) > 500 ->
            void_refused(state, id, "reason must be 1-500 characters")

          match?(
            %{"state" => s} when s in ["announcing", "announced", "executing", "cancelling"],
            job.void
          ) ->
            void_refused(state, id, "a void is already in progress")

          true ->
            seq = ((job.void || %{})["seq"] || 0) + 1

            void = %{
              "state" => "announcing",
              "reason" => reason,
              "seq" => seq,
              "tx" => nil,
              "executable_at" => nil,
              "next_at" => now_ms(state)
            }

            event(state, :void_requested, :warning, %{oracle_id: id, reason: reason})
            put_job(state, %{job | void: void})
        end
    end
  end

  defp operator_cancel_void(id, state) do
    case Map.get(state.jobs, id) do
      %{void: %{"state" => s} = void} = job when s in ["announcing", "announced"] ->
        put_job(state, %{
          job
          | void: %{void | "state" => "cancelling", "tx" => nil, "next_at" => now_ms(state)}
        })

      _ ->
        void_refused(state, id, "no announced void to cancel")
    end
  end

  defp void_refused(state, id, why) do
    send_out(state, %{action: "void", oracle_id: id, status: "refused", reason: why})
    event(state, :void_refused, :warning, %{oracle_id: id, reason: why})
    state
  end

  # ── ticking ─────────────────────────────────────────────────────────────────

  defp do_tick(state, opts \\ []) do
    now = now_ms(state)
    only = Keyword.get(opts, :only)
    running = state.tasks |> Map.values() |> Enum.map(&elem(&1, 0)) |> MapSet.new()

    due =
      state.jobs
      |> Enum.filter(fn {id, job} ->
        not Job.terminal?(job.state) and (is_nil(only) or id == only) and
          not MapSet.member?(running, id) and due?(job, now)
      end)
      |> Enum.map(fn {id, job} -> {id, job, lane(job, now)} end)

    if state.async? do
      slots = max(state.max_concurrency - map_size(state.tasks), 0)

      due
      |> Enum.take(slots)
      |> Enum.reduce(state, fn {id, job, lane}, st ->
        task = Task.async(fn -> {:oracle_step, id, lane, safe_step(job, lane, st)} end)
        %{st | tasks: Map.put(st.tasks, task.ref, {id, lane})}
      end)
    else
      Enum.reduce(due, state, fn {id, _job, lane}, st ->
        case Map.get(st.jobs, id) do
          nil -> st
          job -> safe_apply(id, lane, safe_step(job, lane, st), st)
        end
      end)
    end
  end

  defp lane(%{void: %{"next_at" => at, "state" => s}}, now)
       when is_integer(at) and at <= now and
              s in ["announcing", "announced", "executing", "cancelling"],
       do: :void

  defp lane(%{expire: %{"state" => "scheduled", "next_at" => at}}, now)
       when is_integer(at) and at <= now,
       do: :expire

  defp lane(_job, _now), do: :main

  # The earliest time any lane of the job is due; nil when nothing is. An `expiring`
  # job has no main-lane work left.
  defp due_at(job) do
    main = if job.state == "expiring", do: nil, else: job.next_check_at || 0

    void =
      case job.void do
        %{"next_at" => at, "state" => s}
        when is_integer(at) and s in ["announcing", "announced", "executing", "cancelling"] ->
          at

        _ ->
          nil
      end

    expire =
      case job.expire do
        %{"state" => "scheduled", "next_at" => at} when is_integer(at) -> at
        _ -> nil
      end

    [main, void, expire] |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end)
  end

  defp due?(job, now) do
    case due_at(job) do
      at when is_integer(at) -> at <= now
      _ -> false
    end
  end

  defp safe_step(job, lane, state) do
    case lane do
      :void -> void_step(job, state)
      :expire -> expire_step(job, state)
      _ -> step(job, state)
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # ── steps (run inside a task: pure w.r.t. shard state, may call the client) ──

  defp step(job, state) do
    if window_deadline_passed?(job, state) and
         job.state in ["waiting_freeze", "resolving", "polling"] do
      :window_deadline
    else
      do_step(job, state)
    end
  end

  defp do_step(%{state: "preparing"} = job, state) do
    spec = job.spec
    owner = state.client_mod.address(state.client_ctx)
    read_factory = fn m, a -> state.client_mod.read(state.client_ctx, state.factory, m, a) end

    cond do
      job.oracle_address ->
        verify_oracle(job, job.oracle_address, owner, state)

      match?(%{"tx_id" => t} when is_binary(t), job.tx) ->
        case tx_poll(job.tx, state) do
          :ok ->
            case IntelligentOracle.find_created(read_factory, job.id, owner) do
              {:ok, addr} -> verify_oracle(job, addr, owner, state)
              :not_found -> {:pending, :oracle_not_in_registry}
              {:error, r} -> {:error, r}
            end

          other ->
            other
        end

      true ->
        # Before paying for a create, look for one that already landed (a restart
        # between the tx and its bookkeeping, or a lost ledger).
        case (job.tx || %{})["tries"] in [nil, 0] &&
               IntelligentOracle.find_created(read_factory, job.id, owner) do
          {:ok, addr} ->
            verify_oracle(job, addr, owner, state)

          {:error, r} ->
            {:error, r}

          _ ->
            with {:ok, kind, params} <-
                   state.spec_mod.create_params(spec, %{
                     evidence_proxy_url: (state.evidence_proxy || %{})[:url]
                   }) do
              {method, args} = IntelligentOracle.create_call(kind, params)
              tx_send(job, :main, "prepare_oracle", state.factory, method, args, state)
            end
        end
    end
  end

  defp do_step(%{state: "anchoring"} = job, state) do
    cond do
      is_nil(job.anchor) ->
        case Genswarms.Oracle.Strategy.NextEvent.find_anchor(job, ctx(state)) do
          {:ok, anchor} -> {:anchor_found, anchor}
          {:error, r} -> {:error, r}
        end

      match?(%{"tx_id" => t} when is_binary(t), job.tx) ->
        case tx_poll(job.tx, state) do
          :ok -> :anchored
          other -> other
        end

      true ->
        {m, a} = IntelligentOracle.set_anchor_call(job.anchor["url"])
        tx_send(job, :main, "set_anchor", job.oracle_address, m, a, state)
    end
  end

  defp do_step(%{state: "waiting_ready_ack"}, _state), do: {:resend, :oracle_ready}
  defp do_step(%{state: "waiting_freeze"}, _state), do: {:resend, :freeze}
  defp do_step(%{state: "awaiting_ack"}, _state), do: {:resend, :resolve}

  defp do_step(%{state: "waiting_resolution"} = job, state) do
    strategy(job, state).waiting_resolution(job, ctx(state), now_ms(state))
  end

  defp do_step(%{state: "resolving"} = job, state) do
    {m, a} = IntelligentOracle.resolve_call(job.evidence_url, attempt_key(job))
    tx_send(job, :main, "resolve_oracle", job.oracle_address, m, a, state)
  end

  defp do_step(%{state: "polling"} = job, state) do
    case tx_poll(job.tx, state) do
      :ok -> read_outcome(job, state)
      other -> other
    end
  end

  defp do_step(%{state: "evidence_window"} = job, state) do
    now_s = div(now_ms(state), 1000)

    case job.window do
      %{"deadline_at" => d} when is_integer(d) and now_s >= d -> :window_deadline
      %{"deadline_at" => d} when is_integer(d) -> {:schedule, d * 1000}
      _ -> :window_deadline
    end
  end

  defp do_step(_job, _state), do: :noop

  defp verify_oracle(job, addr, owner, state) do
    case state.client_mod.read(state.client_ctx, addr, "get_dict", []) do
      {:ok, dict} ->
        case IntelligentOracle.verify_created(dict, job.spec, owner) do
          :ok ->
            {:oracle_prepared, addr,
             %{
               "create_tx" => (job.tx || %{})["tx_id"],
               "contract_version" => dict["contract_version"]
             }}

          {:error, r} ->
            {:fatal, {:oracle_mismatch, addr, r}}
        end

      # The child deploy runs after the create is finalized; until then the address
      # has no code.
      {:error, _} ->
        {:pending, :oracle_deploying, %{oracle_address: addr}}
    end
  end

  defp read_outcome(job, state) do
    case state.client_mod.read(state.client_ctx, job.oracle_address, "get_dict", []) do
      {:ok, dict} ->
        case IntelligentOracle.interpret(dict, attempt_key(job)) do
          :pending -> {:pending, :attempt_not_recorded}
          {:error, r} -> {:error, r}
          verdict -> {:verdict, verdict}
        end

      {:error, r} ->
        {:error, r}
    end
  end

  defp void_step(%{void: void} = job, state) do
    case void["state"] do
      "announced" ->
        if now_ms(state) >= (void["executable_at"] || 0) * 1000,
          do: :void_execute_now,
          else: {:void_wait, void["executable_at"] * 1000}

      s when s in ["announcing", "executing", "cancelling"] ->
        kind =
          %{
            "announcing" => "announce_void",
            "executing" => "execute_void",
            "cancelling" => "cancel_void"
          }[s]

        if match?(%{"tx_id" => t} when is_binary(t), void["tx"]) do
          case tx_poll(void["tx"], state) do
            :ok ->
              case state.client_mod.read(state.client_ctx, job.oracle_address, "get_dict", []) do
                {:ok, dict} -> {:void_done, s, dict}
                {:error, r} -> {:error, r}
              end

            other ->
              other
          end
        else
          {m, a} =
            case s do
              "announcing" -> IntelligentOracle.announce_void_call(void["reason"])
              "executing" -> IntelligentOracle.execute_void_call()
              "cancelling" -> IntelligentOracle.cancel_void_call()
            end

          tx_send(job, :void, "#{kind}:#{void["seq"]}", job.oracle_address, m, a, state)
        end

      _ ->
        :noop
    end
  end

  # expire(): after a refund, once resolution_date + refund_after_seconds has passed.
  # An oracle that is already final (expired by anyone, voided or resolved) is done.
  defp expire_step(%{expire: ex} = job, state) do
    cond do
      match?(%{"tx_id" => t} when is_binary(t), ex["tx"]) ->
        case tx_poll(ex["tx"], state) do
          :ok ->
            case final_status(job, state) do
              {:final, status} -> {:expire_done, status}
              :active -> {:tx_failed, ex["tx"], "expire finalized but the oracle is not final"}
              {:error, r} -> {:error, r}
            end

          {:tx_failed, _tx, _why} = failed ->
            case final_status(job, state) do
              {:final, status} -> {:expire_done, status}
              _ -> failed
            end

          other ->
            other
        end

      now_ms(state) < ex["at"] * 1000 ->
        {:expire_wait, ex["at"] * 1000}

      true ->
        case final_status(job, state) do
          {:final, status} ->
            {:expire_done, status}

          :active ->
            {m, a} = IntelligentOracle.expire_call()
            # Not submission-scoped: one expire per oracle.
            key_job = %{job | submission: nil}
            tx_send(key_job, :expire, "expire_oracle", job.oracle_address, m, a, state)

          {:error, r} ->
            {:error, r}
        end
    end
  end

  defp final_status(job, state) do
    case state.client_mod.read(state.client_ctx, job.oracle_address, "get_dict", []) do
      {:ok, %{"status" => status}} ->
        if IntelligentOracle.status_final?(status), do: {:final, status}, else: :active

      {:ok, other} ->
        {:error, {:unexpected_dict, other}}

      {:error, r} ->
        {:error, r}
    end
  end

  # ── transactions ─────────────────────────────────────────────────────────────

  defp tx_send(job, lane, kind, to, method, args, state) do
    tx =
      case lane do
        :void -> job.void["tx"]
        :expire -> job.expire["tx"]
        _ -> job.tx
      end

    tries = if match?(%{"kind" => ^kind}, tx), do: tx["tries"] || 0, else: 0
    base = ActionKey.gateway_key(job, kind)
    key = ActionKey.tx_key(base, tries)
    runner_key = ActionKey.tx_key(ActionKey.runner_key(job, kind), tries)
    request = %{"oracle_id" => job.id, "state" => job.state, "to" => to, "method" => method}

    ActionRunner.run(state.store_mod, job.id, kind, runner_key, request, fn ->
      case state.client_mod.write(state.client_ctx, key, to, method, args, []) do
        {:ok, %{tx_id: id}} -> {:ok, %{"tx_id" => id}}
        {:error, r} -> {:transport_error, r}
      end
    end)
    |> case do
      {:ok, %{"tx_id" => id}} ->
        {:tx_sent, %{"kind" => kind, "tx_id" => id, "tries" => tries, "action_key" => key}}

      {:transport_error, r} ->
        {:error, r}

      {:error, r} ->
        {:error, r}

      other ->
        {:error, {:unexpected_action_result, other}}
    end
  end

  defp tx_poll(%{"tx_id" => id} = tx, state) when is_binary(id) do
    case state.client_mod.tx_status(state.client_ctx, id) do
      {:ok, %{final: true, successful: true}} -> :ok
      {:ok, %{final: true} = s} -> {:tx_failed, tx, s.execution_result || s.status}
      {:ok, _} -> {:pending, :tx_processing}
      {:error, r} -> {:error, r}
    end
  end

  defp tx_poll(_tx, _state), do: {:error, :no_tx}

  # ── applying results (in the shard process) ─────────────────────────────────

  # A bug in one job's transition must not take the shard (and every other job on it)
  # down: log it, keep the persisted state, retry with backoff.
  defp safe_apply(id, lane, result, state) do
    apply_result(id, lane, result, state)
  rescue
    e ->
      Logger.error(
        "[#{state.name}] job #{id}: applying #{inspect(result)} raised: #{Exception.message(e)}"
      )

      touch_error(id, "internal: " <> Exception.message(e), state)
  end

  defp apply_result(_id, _lane, :noop, state), do: state

  defp apply_result(id, _lane, {:resend, kind}, state),
    do: update_job(id, state, fn job -> resend(job, kind, state) end)

  defp apply_result(id, _lane, {:schedule, at}, state),
    do: update_job(id, state, &%{&1 | next_check_at: at})

  defp apply_result(id, :void, {:void_wait, at}, state),
    do: update_job(id, state, fn job -> %{job | void: Map.put(job.void, "next_at", at)} end)

  defp apply_result(id, :expire, {:expire_wait, at}, state),
    do: update_job(id, state, fn job -> %{job | expire: Map.put(job.expire, "next_at", at)} end)

  defp apply_result(id, :expire, {:expire_done, status}, state) do
    update_job(id, state, fn job ->
      event(state, :oracle_expired, :info, %{
        oracle_id: id,
        oracle_address: job.oracle_address,
        oracle_status: status
      })

      expire =
        Map.merge(job.expire, %{
          "state" => "done",
          "tx" => nil,
          "next_at" => nil,
          "oracle_status" => status
        })

      finish_expiring(%{job | expire: expire})
    end)
  end

  defp apply_result(id, lane, {:pending, status}, state),
    do: apply_result(id, lane, {:pending, status, %{}}, state)

  defp apply_result(id, lane, {:pending, status, changes}, state) do
    update_job(id, state, fn job ->
      job = Map.merge(job, changes)
      next = now_ms(state) + state.poll_interval_ms

      case lane do
        :void -> %{job | void: Map.put(job.void, "next_at", next)}
        :expire -> %{job | expire: Map.put(job.expire, "next_at", next)}
        _ -> %{job | last_status: to_string(status), next_check_at: next}
      end
    end)
  end

  defp apply_result(id, lane, {:error, reason}, state) when lane in [:void, :expire] do
    update_job(id, state, fn job ->
      key = if lane == :void, do: :void, else: :expire
      next = now_ms(state) + backoff_ms(state, 3)

      job
      |> Map.put(:last_error, inspect(reason))
      |> Map.update!(key, &Map.put(&1, "next_at", next))
    end)
  end

  defp apply_result(id, _lane, {:error, reason}, state),
    do: touch_error(id, inspect(reason), state)

  defp apply_result(id, _lane, {:fatal, reason}, state) do
    event(state, :oracle_failed, :error, %{oracle_id: id, reason: inspect(reason)})

    update_job(
      id,
      state,
      &%{&1 | state: "failed", last_error: inspect(reason), next_check_at: nil}
    )
    |> drop_terminal(id)
  end

  defp apply_result(id, :void, {:tx_sent, tx}, state),
    do:
      update_job(id, state, fn job ->
        %{
          job
          | void:
              job.void
              |> Map.put("tx", tx)
              |> Map.put("next_at", now_ms(state) + state.poll_interval_ms)
        }
      end)

  defp apply_result(id, :expire, {:tx_sent, tx}, state) do
    event(state, :tx_sent, :info, %{
      oracle_id: id,
      kind: tx["kind"],
      tx_id: tx["tx_id"],
      tries: tx["tries"]
    })

    update_job(id, state, fn job ->
      %{
        job
        | expire:
            job.expire
            |> Map.put("tx", tx)
            |> Map.put("next_at", now_ms(state) + state.poll_interval_ms)
      }
    end)
  end

  defp apply_result(id, :main, {:tx_sent, tx}, state) do
    update_job(id, state, fn job ->
      next_state = if job.state == "resolving", do: "polling", else: job.state

      event(state, :tx_sent, :info, %{
        oracle_id: id,
        kind: tx["kind"],
        tx_id: tx["tx_id"],
        tries: tx["tries"]
      })

      %{
        job
        | tx: tx,
          state: next_state,
          last_status: "#{tx["kind"]}_sent",
          next_check_at: now_ms(state) + state.poll_interval_ms,
          attempt: 0
      }
    end)
  end

  defp apply_result(id, lane, {:tx_failed, tx, why}, state) do
    tries = (tx["tries"] || 0) + 1

    event(state, :tx_failed, :warning, %{
      oracle_id: id,
      kind: tx["kind"],
      tx_id: tx["tx_id"],
      tries: tries,
      why: inspect(why)
    })

    failed_tx = %{"kind" => tx["kind"], "tx_id" => nil, "tries" => tries}

    cond do
      lane == :expire and tries >= state.max_tx_tries ->
        update_job(id, state, fn job ->
          event(state, :expire_failed, :error, %{
            oracle_id: id,
            oracle_address: job.oracle_address,
            why: inspect(why)
          })

          finish_expiring(%{
            job
            | expire: %{job.expire | "state" => "failed", "tx" => nil, "next_at" => nil},
              last_error: "expire failed: #{inspect(why)}"
          })
        end)

      lane == :expire ->
        update_job(id, state, fn job ->
          %{
            job
            | expire:
                job.expire
                |> Map.put("tx", failed_tx)
                |> Map.put("next_at", now_ms(state) + backoff_ms(state, tries))
          }
        end)

      lane == :void and tries >= state.max_tx_tries ->
        update_job(id, state, fn job ->
          event(state, :void_failed, :error, %{oracle_id: id, step: job.void["state"]})

          send_out(state, %{
            action: "void",
            oracle_id: id,
            status: "failed",
            step: job.void["state"]
          })

          %{job | void: %{job.void | "state" => "failed", "tx" => nil}}
        end)

      lane == :void ->
        update_job(id, state, fn job ->
          %{
            job
            | void:
                job.void
                |> Map.put("tx", failed_tx)
                |> Map.put("next_at", now_ms(state) + backoff_ms(state, tries))
          }
        end)

      tries >= state.max_tx_tries ->
        case Map.get(state.jobs, id) do
          %{state: "polling"} = job ->
            # The resolve kept reverting ([TRANSIENT] sources): count it as an
            # undetermined attempt so the window / refund rules still apply.
            undetermined(
              %{job | tx: nil},
              "resolve transaction kept failing: #{inspect(why)}",
              %{"error" => inspect(why)},
              state
            )

          _ ->
            apply_result(id, :main, {:fatal, {:tx_kept_failing, tx["kind"], why}}, state)
        end

      true ->
        update_job(id, state, fn job ->
          job_state = if job.state == "polling", do: "resolving", else: job.state

          %{
            job
            | tx: failed_tx,
              state: job_state,
              last_status: "#{tx["kind"]}_failed",
              last_error: inspect(why),
              next_check_at: now_ms(state) + backoff_ms(state, tries)
          }
        end)
    end
  end

  defp apply_result(id, _lane, {:oracle_prepared, addr, meta}, state) do
    now = now_ms(state)

    update_job(id, state, fn job ->
      job = %{
        job
        | oracle_address: addr,
          meta: Map.merge(job.meta || %{}, meta),
          tx: nil,
          attempt: 0,
          last_error: nil,
          last_status: "oracle_prepared",
          last_transition_at: now
      }

      event(state, :oracle_prepared, :info, %{oracle_id: id, oracle_address: addr})

      if strategy(job, state).needs_anchor?(job),
        do: %{job | state: "anchoring", next_check_at: now},
        else: go_ready(job, state)
    end)
  end

  defp apply_result(id, _lane, {:anchor_found, anchor}, state),
    do: update_job(id, state, &%{&1 | anchor: anchor, next_check_at: now_ms(state)})

  defp apply_result(id, _lane, :anchored, state) do
    update_job(id, state, fn job ->
      go_ready(
        %{
          job
          | tx: nil,
            meta: Map.put(job.meta || %{}, "anchor", job.anchor),
            last_status: "anchored"
        },
        state
      )
    end)
  end

  defp apply_result(id, _lane, {:start_grace, reason}, state) do
    now = now_ms(state)

    update_job(
      id,
      state,
      &%{
        &1
        | grace_started_at: now,
          last_error: inspect(reason),
          last_status: "source_unavailable_grace",
          next_check_at: now + state.poll_interval_ms
      }
    )
  end

  defp apply_result(id, _lane, {:evidence_ready, url, evidence}, state) do
    case Map.get(state.jobs, id) do
      nil ->
        state

      job ->
        to_resolution(
          %{job | evidence_url: url, evidence: evidence || %{}, tx: nil},
          "#{id}:freeze",
          state
        )
    end
  end

  defp apply_result(id, _lane, {:refund, reason, evidence}, state) do
    update_job(id, state, fn job ->
      finalize(%{job | evidence: evidence || %{}}, "refund", %{reason: reason}, state)
    end)
  end

  defp apply_result(id, _lane, {:verdict, verdict}, state) do
    case Map.get(state.jobs, id) do
      nil ->
        state

      job ->
        job = %{job | tx: nil}

        case verdict do
          {:resolved, info} ->
            job = credit_submission(job, :resolved, nil, state)

            put_job(
              state,
              finalize(
                job,
                "resolved",
                %{
                  outcome: info.outcome,
                  outcome_index: info.outcome_index,
                  outcome_code: info.outcome_code,
                  analysis: info.analysis,
                  reason: "oracle resolved"
                },
                state
              )
            )

          {:void, info} ->
            put_job(
              state,
              finalize(
                job,
                "void",
                %{
                  outcome_code: info.outcome_code,
                  reason: "oracle void (#{info.void_kind}): #{info.void_reason}"
                },
                state
              )
            )

          {:undetermined, info} ->
            undetermined(
              %{job | analysis: info.analysis},
              "oracle #{info.status || "undetermined"}",
              %{},
              state
            )
        end
    end
  end

  defp apply_result(id, _lane, :window_deadline, state) do
    case Map.get(state.jobs, id) do
      %{window: window} = job when is_map(window) ->
        now_s = div(now_ms(state), 1000)

        case EvidenceWindow.deadline_plan(window, now_s, state.evidence_window) do
          {:defer, window, n, new_deadline} ->
            event(state, :evidence_deadline_deferred, :info, %{
              oracle_id: id,
              deferrals: n,
              deadline_at: new_deadline
            })

            put_job(state, %{
              job
              | window: window,
                next_check_at: min(job.next_check_at || 0, new_deadline * 1000)
            })

          {:fire, window, pending?} ->
            send_out(state, %{
              action: "evidence_window",
              oracle_id: id,
              status: "closed",
              deadline_at: window["deadline_at"]
            })

            reason =
              if pending?,
                do: "evidence window closed with an attempt still in flight",
                else: "evidence window closed without a resolving source"

            put_job(
              state,
              finalize(%{job | window: window, tx: nil}, "refund", %{reason: reason}, state)
            )
        end

      _ ->
        state
    end
  end

  defp apply_result(id, :void, :void_execute_now, state),
    do:
      update_job(id, state, fn job ->
        %{
          job
          | void: %{job.void | "state" => "executing", "tx" => nil, "next_at" => now_ms(state)}
        }
      end)

  defp apply_result(id, :void, {:void_done, step, dict}, state) do
    case Map.get(state.jobs, id) do
      nil ->
        state

      job ->
        case step do
          "announcing" ->
            at = IntelligentOracle.void_executable_at(dict) || div(now_ms(state), 1000)

            send_out(state, %{
              action: "void",
              oracle_id: id,
              status: "announced",
              reason: job.void["reason"],
              executable_at: at
            })

            event(state, :void_announced, :warning, %{
              oracle_id: id,
              reason: job.void["reason"],
              executable_at: at
            })

            put_job(state, %{
              job
              | void:
                  Map.merge(job.void, %{
                    "state" => "announced",
                    "tx" => nil,
                    "executable_at" => at,
                    "next_at" => at * 1000
                  })
            })

          "cancelling" ->
            send_out(state, %{action: "void", oracle_id: id, status: "cancelled"})
            event(state, :void_cancelled, :info, %{oracle_id: id})

            put_job(state, %{
              job
              | void: %{job.void | "state" => "cancelled", "tx" => nil, "next_at" => nil}
            })

          "executing" ->
            case IntelligentOracle.interpret(dict, nil) do
              {:void, info} ->
                send_out(state, %{action: "void", oracle_id: id, status: "executed"})
                event(state, :void_executed, :warning, %{oracle_id: id})

                job = %{
                  job
                  | void: %{job.void | "state" => "executed", "tx" => nil, "next_at" => nil},
                    tx: nil
                }

                put_job(
                  state,
                  finalize(
                    job,
                    "void",
                    %{
                      outcome_code: info.outcome_code,
                      reason: "admin void: #{job.void["reason"]}"
                    },
                    state
                  )
                )

              _ ->
                # A resolution landed first: the oracle is final and the void cannot run.
                send_out(state, %{action: "void", oracle_id: id, status: "superseded"})

                put_job(state, %{
                  job
                  | void: %{job.void | "state" => "superseded", "tx" => nil, "next_at" => nil},
                    next_check_at: now_ms(state)
                })
            end
        end
    end
  end

  defp apply_result(id, _lane, other, state) do
    Logger.warning("[#{state.name}] job #{id}: unexpected step result #{inspect(other)}")
    touch_error(id, inspect(other), state)
  end

  # ── transition helpers ───────────────────────────────────────────────────────

  defp go_ready(job, state) do
    now = now_ms(state)
    job = send_oracle_ready(job, state)

    if state.owner_acks,
      do: %{
        job
        | state: "waiting_ready_ack",
          attempt: 1,
          next_check_at: now + backoff_ms(state, 1),
          last_transition_at: now
      },
      else: %{
        job
        | state: "waiting_resolution",
          attempt: 0,
          next_check_at: now,
          last_transition_at: now
      }
  end

  # Evidence is known; the oracle must not analyse it until the owner froze (when
  # freeze is required). The barrier is persisted before the first freeze request:
  # only a literal store :ok exposes it.
  defp to_resolution(job, nonce, state) do
    now = now_ms(state)

    case state.freeze do
      :skip ->
        put_job(state, %{
          job
          | state: "resolving",
            attempt: 0,
            next_check_at: now,
            last_transition_at: now,
            last_status: "evidence_ready"
        })

      _ ->
        job = %{
          job
          | state: "waiting_freeze",
            freeze_nonce: nonce,
            attempt: 1,
            next_check_at: now + backoff_ms(state, 1),
            last_status: "freeze_sent",
            last_transition_at: now
        }

        case put_job_checked(state, job) do
          {:ok, state} ->
            send_freeze(job, state)
            state

          {:error, state} ->
            state
        end
    end
  end

  defp undetermined(job, reason, evidence, state) do
    now = now_ms(state)
    now_s = div(now, 1000)

    cond do
      # A submission came back undetermined: the window stays open.
      is_map(job.window) and job.submission != nil ->
        job = credit_submission(job, :undetermined, reason, state)
        deadline = job.window["deadline_at"]

        send_out(state, %{
          action: "evidence_window",
          oracle_id: job.id,
          status: "undetermined",
          deadline_at: deadline,
          reason: reason
        })

        put_job(state, %{
          job
          | state: "evidence_window",
            submission: nil,
            evidence_url: nil,
            next_check_at: deadline * 1000,
            last_status: "submission_undetermined",
            last_transition_at: now
        })

      is_map(job.window) ->
        put_job(state, %{
          job
          | state: "evidence_window",
            next_check_at: job.window["deadline_at"] * 1000
        })

      true ->
        case strategy(job, state).on_undetermined(job, ctx(state), now) do
          :open_window ->
            {:ok, at} = state.spec_mod.deadline(job.spec)
            deadline = EvidenceWindow.deadline(at, state.evidence_window)
            window = EvidenceWindow.open(deadline, now_s)
            domains = state.spec_mod.accepted_domains(job.spec)

            send_out(state, %{
              action: "evidence_window",
              oracle_id: job.id,
              status: "open",
              deadline_at: deadline,
              accepted_domains: domains,
              reason: reason
            })

            event(state, :evidence_window_open, :info, %{
              oracle_id: job.id,
              deadline_at: deadline,
              accepted_domains: domains
            })

            if state.finder do
              send_out(state, %{
                action: "find_evidence",
                oracle_id: job.id,
                claim: state.spec_mod.claim(job.spec),
                accepted_domains: domains,
                deadline_at: deadline
              })
            end

            put_job(state, %{
              job
              | state: "evidence_window",
                window: window,
                evidence_url: nil,
                next_check_at: deadline * 1000,
                last_status: "evidence_window_open",
                last_transition_at: now
            })

          {:refund, why} ->
            put_job(
              state,
              finalize(
                %{job | evidence: Map.merge(job.evidence || %{}, evidence)},
                "refund",
                %{reason: "#{why}: #{reason}"},
                state
              )
            )
        end
    end
  end

  defp credit_submission(%{window: window, submission: sub} = job, verdict, reason, state)
       when is_map(window) and is_map(sub) do
    case EvidenceWindow.apply_verdict(window, verdict, sub, reason, div(now_ms(state), 1000)) do
      {_, window} -> %{job | window: window}
      :noop -> job
    end
  end

  defp credit_submission(job, _verdict, _reason, _state), do: job

  defp finalize(job, result, fields, state) do
    now = now_ms(state)

    job =
      Map.merge(job, %{
        result: result,
        outcome: Map.get(fields, :outcome),
        outcome_index: Map.get(fields, :outcome_index),
        outcome_code:
          Map.get(
            fields,
            :outcome_code,
            if(result == "resolved", do: nil, else: IntelligentOracle.void_code())
          ),
        analysis: Map.get(fields, :analysis, job.analysis),
        reason: Map.get(fields, :reason),
        last_transition_at: now,
        last_status: result
      })

    job = job |> plan_expire(state) |> send_resolve(state)

    if state.owner_acks,
      do: %{job | state: "awaiting_ack", attempt: 1, next_check_at: now + backoff_ms(state, 1)},
      else: %{job | state: settled_state(job), next_check_at: nil}
  end

  # A refund settles off chain; the oracle itself stays Active until expire().
  defp plan_expire(%{result: "refund", oracle_address: addr, expire: nil} = job, state)
       when is_binary(addr) do
    after_s = job.spec["refund_after_seconds"] || 0

    with true <- is_integer(after_s) and after_s > 0,
         {:ok, deadline} <- state.spec_mod.deadline(job.spec) do
      at = deadline + after_s

      event(state, :expire_scheduled, :info, %{
        oracle_id: job.id,
        oracle_address: addr,
        expire_at: at
      })

      %{
        job
        | expire: %{
            "state" => "scheduled",
            "at" => at,
            "tx" => nil,
            "next_at" => max(at * 1000, now_ms(state))
          }
      }
    else
      _ ->
        event(state, :expire_unavailable, :warning, %{
          oracle_id: job.id,
          oracle_address: addr,
          reason:
            "refund settled off chain, but the oracle has no refund window " <>
              "(refund_after_seconds = 0): it stays Active on chain"
        })

        job
    end
  end

  defp plan_expire(job, _state), do: job

  defp expire_pending?(job), do: match?(%{"state" => "scheduled"}, job.expire)

  # Where a job goes once the owner has its result: `expiring` while an expire() is
  # still owed, else `resolved`.
  defp settled_state(job), do: if(expire_pending?(job), do: "expiring", else: "resolved")

  defp finish_expiring(%{state: "expiring"} = job),
    do: %{job | state: "resolved", next_check_at: nil, last_status: "expired"}

  defp finish_expiring(job), do: job

  defp resend(job, kind, state) do
    attempt = (job.attempt || 0) + 1

    if attempt == @max_delivery_resends + 1 do
      event(state, :delivery_unacked, :warning, %{
        oracle_id: job.id,
        kind: kind,
        attempt: attempt,
        max_resends: @max_delivery_resends
      })
    end

    job =
      case kind do
        :oracle_ready -> send_oracle_ready(job, state)
        :freeze -> send_freeze(job, state)
        :resolve -> send_resolve(job, state)
      end

    %{job | attempt: attempt, next_check_at: now_ms(state) + backoff_ms(state, attempt)}
  end

  defp send_oracle_ready(job, state) do
    send_out(state, %{
      action: "oracle_ready",
      oracle_id: job.id,
      oracle_address: job.oracle_address,
      kind: job.spec["kind"],
      meta: job.meta || %{},
      owner_meta: job.owner_meta
    })

    job
  end

  defp send_freeze(job, state) do
    send_out(state, %{
      action: "freeze",
      oracle_id: job.id,
      nonce: job.freeze_nonce,
      evidence_url: job.evidence_url
    })

    job
  end

  defp send_resolve(job, state) do
    msg =
      %{
        action: "resolve",
        oracle_id: job.id,
        oracle_address: job.oracle_address,
        result: job.result,
        outcome: job.outcome,
        outcome_index: job.outcome_index,
        outcome_code: job.outcome_code,
        reason: job.reason,
        evidence: job.evidence,
        owner_meta: job.owner_meta
      }
      |> then(fn m -> if job.submission, do: Map.put(m, :submission, job.submission), else: m end)
      |> then(fn m ->
        if job.window && job.window["resolved_by"],
          do: Map.put(m, :resolved_by, job.window["resolved_by"]),
          else: m
      end)

    send_out(state, msg)

    event(state, :oracle_result, :info, %{
      oracle_id: job.id,
      result: job.result,
      outcome: job.outcome,
      reason: job.reason
    })

    job
  end

  defp send_out(state, msg) do
    state.deliver_fn.(
      state.router,
      state.name,
      Jason.encode!(Deliver.jsonable(Map.put(msg, :shard, state.shard)))
    )
  rescue
    e -> Logger.warning("[#{state.name}] delivery failed: #{Exception.message(e)}")
  end

  defp touch_error(id, reason, state) do
    update_job(id, state, fn job ->
      attempt = (job.attempt || 0) + 1

      event(state, :oracle_retry, :warning, %{
        oracle_id: job.id,
        state: job.state,
        attempt: attempt,
        action_key: ActionKey.retry_key(job),
        last_error: reason
      })

      %{
        job
        | attempt: attempt,
          last_error: reason,
          last_status: "error",
          next_check_at: now_ms(state) + backoff_ms(state, attempt)
      }
    end)
  end

  defp window_deadline_passed?(%{window: %{"deadline_at" => d}}, state) when is_integer(d),
    do: div(now_ms(state), 1000) >= d

  defp window_deadline_passed?(_job, _state), do: false

  # The on-chain attempt key: the gateway key of the resolve action (submission-scoped
  # in the evidence window). Retries after a reverted tx reuse it (the key stays free).
  defp attempt_key(job), do: ActionKey.gateway_key(job, "resolve_oracle")

  defp strategy(job, state), do: state.spec_mod.strategy(job.spec)

  defp ctx(state) do
    %{
      spec_mod: state.spec_mod,
      readers: state.readers,
      evidence_proxy: state.evidence_proxy,
      poll_interval_ms: state.poll_interval_ms,
      grace_sec: state.grace_sec,
      store_mod: state.store_mod,
      evidence_window: state.evidence_window
    }
  end

  defp event(state, name, level, payload),
    do: Notify.emit(state.notify, name, level, Map.put(payload, :shard, state.shard))

  defp update_job(id, state, fun) do
    case Map.get(state.jobs, id) do
      nil -> state
      job -> put_job(state, fun.(job)) |> drop_terminal(id)
    end
  end

  defp put_job(state, job) do
    _ = state.store_mod.save_job(job.id, job.state, Job.to_data(job))
    %{state | jobs: Map.put(state.jobs, job.id, job)}
  end

  defp put_job_checked(state, job) do
    result =
      try do
        state.store_mod.save_job(job.id, job.state, Job.to_data(job))
      rescue
        e -> {:raised, Exception.message(e)}
      catch
        kind, reason -> {:caught, kind, reason}
      end

    case result do
      :ok ->
        {:ok, %{state | jobs: Map.put(state.jobs, job.id, job)}}

      failure ->
        Logger.warning("[#{state.name}] persistence refused (#{job.id}): #{inspect(failure)}")
        {:error, state}
    end
  end

  defp drop_terminal(state, id) do
    case Map.get(state.jobs, id) do
      %{state: s} when s in ["resolved", "failed"] -> %{state | jobs: Map.delete(state.jobs, id)}
      _ -> state
    end
  end

  defp maybe_schedule_tick(%{auto_tick: false} = state), do: state

  # Every slot busy: a finishing task reschedules.
  defp maybe_schedule_tick(%{async?: true, tasks: t, max_concurrency: max} = state)
       when map_size(t) >= max,
       do: state

  # One timer, always for the earliest due job. New work that is due sooner than the
  # armed timer (an ack, a submission) re-arms it; jobs with a step in flight are not
  # counted (their completion reschedules).
  defp maybe_schedule_tick(state) do
    case next_due_at(state) do
      nil ->
        state

      # an armed timer that fires no later than needed (and is not stale) stays
      at when is_integer(state.timer_at) and state.timer_at <= at ->
        if state.timer_at >= now_ms(state), do: state, else: rearm(state, at)

      at ->
        rearm(state, at)
    end
  end

  defp rearm(state, at) do
    if state.timer_ref, do: Process.cancel_timer(state.timer_ref)
    delay = min(max(at - now_ms(state), 0), @max_timer_delay_ms)

    %{
      state
      | timer_ref: Process.send_after(self(), :tick, delay),
        timer_at: now_ms(state) + delay
    }
  end

  defp next_due_at(state) do
    running = state.tasks |> Map.values() |> Enum.map(&elem(&1, 0)) |> MapSet.new()

    state.jobs
    |> Enum.reject(fn {id, job} -> Job.terminal?(job.state) or MapSet.member?(running, id) end)
    |> Enum.map(fn {_id, job} -> due_at(job) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.min(fn -> nil end)
  end

  defp backoff_ms(state, attempt) do
    factor = if attempt <= 1, do: 1, else: round(:math.pow(2, min(attempt - 1, 10)))
    min(state.min_backoff_ms * factor, state.max_backoff_ms)
  end

  defp now_ms(state), do: state.now_ms_fn.()
end
