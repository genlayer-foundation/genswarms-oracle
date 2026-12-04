defmodule Genswarms.Oracle.NextEventTest do
  # tweet_proxy oracles: anchor → next original post → proxy snapshot → resolve;
  # no post by the deadline → sentinel; reader outage past the deadline → grace → refund.
  use ExUnit.Case, async: false

  alias Genswarms.Oracle.{Client, EvidenceReader, Strategy}
  alias Genswarms.Oracle.Test.{Clock, Swarm}

  defp post(id, published_at, opts \\ []) do
    %{
      "id" => to_string(id),
      "url" => "https://x.com/someaccount/status/#{id}",
      "text" => Keyword.get(opts, :text, "post #{id}"),
      "published_at" => published_at,
      "author" => "someaccount",
      "original" => Keyword.get(opts, :original, true)
    }
  end

  defp start(items_agent, proxy_log) do
    reader =
      {EvidenceReader.Static,
       fun: fn _q ->
         case Agent.get(items_agent, & &1) do
           {:error, _} = e -> e
           items -> {:ok, items}
         end
       end}

    http = fn method, url, opts ->
      Agent.update(proxy_log, &[{method, url, Jason.decode!(opts[:body])} | &1])
      {:ok, %{status: 201, body: ""}}
    end

    Swarm.start(
      shard: [
        readers: %{"tweet_proxy" => reader},
        evidence_proxy: %{url: "https://proxy.example.net", write_token: "test-token", http: http},
        grace_sec: 3_600
      ]
    )
  end

  defp spec(id, deadline) do
    %{
      "id" => id,
      "kind" => "tweet_proxy",
      "title" => "Will the account's next post mention a launch?",
      "description" => "The first original post after creation decides.",
      "outcomes" => ["Yes", "No"],
      "rules" => ["Replies and reposts do not count."],
      "resolution_date" => Genswarms.Oracle.Time.iso(deadline),
      "target_handle" => "someaccount",
      "no_event_outcome" => "No"
    }
  end

  defp ready(s, id, deadline) do
    Swarm.send_owner(s, %{action: "create", oracle_id: id, spec: spec(id, deadline)})
    # create, registry, anchor lookup, set_anchor tx, set_anchor poll
    for _ <- 1..5, do: Swarm.tick(s)
    ready = Swarm.last(s, "oracle_ready")
    assert ready, inspect(Swarm.actions(s))
    Swarm.send_owner(s, %{action: "ready_ack", oracle_id: id})
    ready
  end

  setup do
    {:ok, items} = Agent.start_link(fn -> [] end)
    {:ok, log} = Agent.start_link(fn -> [] end)
    {:ok, items: items, log: log}
  end

  test "anchors, finds the next original post, snapshots it, resolves", %{items: items, log: log} do
    s = start(items, log)
    t0 = Clock.now(s.clock)
    Agent.update(items, fn _ -> [post(100, Genswarms.Oracle.Time.iso(t0 - 60))] end)

    r = ready(s, "x-1", t0 + 3_600)
    assert r["meta"]["anchor"]["id"] == "100"
    %{dict: d} = Client.Mock.oracle(s.mock, r["oracle_address"])
    assert d["anchor_url"] == "https://x.com/someaccount/status/100"
    assert d["evidence_proxy_url"] == "https://proxy.example.net/by-url?url={url}"

    # a reply does not count; the next original does
    Agent.update(items, fn l ->
      [
        post(102, Genswarms.Oracle.Time.iso(t0 + 20)),
        post(101, Genswarms.Oracle.Time.iso(t0 + 10), original: false) | l
      ]
    end)

    Client.Mock.push_verdict(s.mock, "x-1", "Yes")
    Swarm.tick(s)
    freeze = Swarm.last(s, "freeze")
    assert freeze["evidence_url"] == "https://x.com/someaccount/status/102"

    assert [{:put, "https://proxy.example.net/e/x-102", %{"text" => "post 102"}}] =
             Agent.get(log, & &1)

    Swarm.send_owner(s, %{action: "freeze_ack", oracle_id: "x-1", nonce: freeze["nonce"]})
    Swarm.tick(s)
    Swarm.tick(s)
    assert %{"result" => "resolved", "outcome" => "Yes"} = Swarm.last(s, "resolve")
  end

  test "no post by the deadline resolves with the sentinel on chain", %{items: items, log: log} do
    s = start(items, log)
    t0 = Clock.now(s.clock)
    Agent.update(items, fn _ -> [post(100, Genswarms.Oracle.Time.iso(t0 - 60))] end)
    r = ready(s, "x-2", t0 + 600)

    Swarm.tick(s)
    assert Swarm.last(s, "freeze") == nil
    Clock.advance(s.clock, 700)
    Swarm.tick(s)
    freeze = Swarm.last(s, "freeze")
    assert freeze["evidence_url"] == "no-event"
    Swarm.send_owner(s, %{action: "freeze_ack", oracle_id: "x-2", nonce: freeze["nonce"]})
    Swarm.tick(s)
    Swarm.tick(s)
    assert %{"result" => "resolved", "outcome" => "No"} = Swarm.last(s, "resolve")
    %{dict: d} = Client.Mock.oracle(s.mock, r["oracle_address"])
    assert [%{"evidence_url" => "no-event"}] = d["attempts"]
  end

  test "a post published after the deadline takes the no-event path", %{items: items, log: log} do
    s = start(items, log)
    t0 = Clock.now(s.clock)
    Agent.update(items, fn _ -> [post(100, Genswarms.Oracle.Time.iso(t0 - 60))] end)
    ready(s, "x-3", t0 + 600)
    Clock.advance(s.clock, 900)
    Agent.update(items, fn l -> [post(105, Genswarms.Oracle.Time.iso(t0 + 800)) | l] end)
    Swarm.tick(s)
    assert %{"evidence_url" => "no-event"} = Swarm.last(s, "freeze")
    assert Agent.get(log, & &1) == []
  end

  test "reader outage past the deadline: grace, then refund", %{items: items, log: log} do
    s = start(items, log)
    t0 = Clock.now(s.clock)
    Agent.update(items, fn _ -> [post(100, Genswarms.Oracle.Time.iso(t0 - 60))] end)
    ready(s, "x-4", t0 + 600)
    Agent.update(items, fn _ -> {:error, {:unavailable, :http_503}} end)
    Clock.advance(s.clock, 700)
    Swarm.tick(s)
    assert Swarm.last(s, "resolve") == nil
    Clock.advance(s.clock, 3_700)
    Swarm.tick(s)

    assert %{"result" => "refund", "reason" => "source unavailable past grace" <> _} =
             Swarm.last(s, "resolve")
  end

  test "published_at parses ISO 8601 and the X legacy format" do
    assert {:ok, 1_700_000_000_000} = Strategy.NextEvent.published_ms("2023-11-14T22:13:20Z")

    assert {:ok, 1_700_000_000_000} =
             Strategy.NextEvent.published_ms("Tue Nov 14 22:13:20 +0000 2023")

    assert {:ok, 1_700_000_000_000} =
             Strategy.NextEvent.published_ms("Tue Nov 14 19:13:20 -0300 2023")

    assert {:error, _} = Strategy.NextEvent.published_ms("yesterday")
  end

  test "reader helpers pick the newest original and the first original after an id" do
    items = [
      post(5, "2023-01-05T00:00:00Z"),
      post(7, "2023-01-07T00:00:00Z", original: false),
      post(6, "2023-01-06T00:00:00Z"),
      post(8, "2023-01-08T00:00:00Z")
    ]

    assert EvidenceReader.latest_original(items)["id"] == "8"
    assert EvidenceReader.next_original_after(items, "5")["id"] == "6"
    assert EvidenceReader.next_original_after(items, "6")["id"] == "8"
    assert EvidenceReader.next_original_after(items, "8") == nil
  end
end
