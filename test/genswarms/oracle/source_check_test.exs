defmodule Genswarms.Oracle.SourceCheckTest do
  use ExUnit.Case, async: false

  alias Genswarms.Oracle.{Client, SourceBlocklist, SourceCheck, Store}
  alias Genswarms.Oracle.Test.Swarm

  @contract "0x00000000000000000000000000000000000005c1"

  setup do
    Store.Memory.ensure_started()
    Store.Memory.reset()
    {:ok, now} = Agent.start_link(fn -> 1_900_000_000 end)
    {:ok, seen} = Agent.start_link(fn -> [] end)

    {:ok, mock} =
      Client.Mock.start_link(
        now_fn: fn -> Agent.get(now, & &1) end,
        source_verdict_fn: fn url, claim ->
          Agent.update(seen, &[{url, claim} | &1])
          if String.contains?(url, "paywalled"), do: "paywall", else: "usable"
        end
      )

    opts =
      SourceCheck.opts_from(%{
        client_mod: Client.Mock,
        client_ctx: mock,
        contract: @contract,
        store_mod: Store.Memory,
        resolver: Swarm.resolver(),
        now_s: fn -> Agent.get(now, & &1) end,
        sleep_fn: fn _ -> :ok end
      })

    {:ok, opts: opts, mock: mock, seen: seen, now: now}
  end

  test "canonicalisation mirrors the contract" do
    assert SourceCheck.canonical_url("  HTTPS://Example.ORG/Path?Q=A#frag ") ==
             "https://example.org/Path?Q=A"

    assert SourceCheck.canonical_url("https://Example.org") == "https://example.org"
    assert SourceCheck.canonical_url("https://EX.org?A=B") == "https://ex.org?A=B"
    assert SourceCheck.normalize_claim("  a \n b\t c ") == "a b c"
  end

  test "claim-aware: checks each source against the claim, domains at their homepage", %{
    opts: opts,
    seen: seen
  } do
    spec = Swarm.web_spec("p-1", 1_900_100_000)
    r = SourceCheck.verify(%{"spec" => spec}, opts)
    assert r["advisory"] == true
    assert r["confidence"] == "sources_look_good"
    assert [{"https://example.org/", claim}] = Agent.get(seen, & &1)
    assert claim =~ "Will the example team win the final?"
    assert claim =~ "The official final score decides."
  end

  test "verdicts are cached per (url, claim) and expire after the TTL", %{
    opts: opts,
    seen: seen,
    now: now
  } do
    req = %{"claim" => "Who won?", "sources" => [%{"url" => "https://example.org/results"}]}
    assert %{"results" => [%{"status" => "usable"}]} = SourceCheck.verify(req, opts)
    assert %{"results" => [%{"cached" => true}]} = SourceCheck.verify(req, opts)
    assert length(Agent.get(seen, & &1)) == 1

    # another claim is another verdict
    SourceCheck.verify(%{req | "claim" => "Who lost?"}, opts)
    assert length(Agent.get(seen, & &1)) == 2

    # after the TTL the contract's own verdict is stale too: a new check is paid for
    Agent.update(now, &(&1 + 8 * 86_400))
    SourceCheck.verify(req, opts)
    assert length(Agent.get(seen, & &1)) == 3
  end

  test "a fresh on-chain verdict is reused without a new check", %{
    opts: opts,
    mock: mock,
    seen: seen
  } do
    {:ok, _} =
      Client.Mock.external_write(mock, "0xother", @contract, "check", [
        "https://example.org/results",
        "Who won?"
      ])

    Agent.update(seen, fn _ -> [] end)
    req = %{"claim" => "Who won?", "sources" => [%{"url" => "https://example.org/results"}]}
    assert %{"results" => [%{"status" => "usable"}]} = SourceCheck.verify(req, opts)
    assert Agent.get(seen, & &1) == []
  end

  test "a paywalled URL and a deny-listed domain lower confidence (still advisory)", %{opts: opts} do
    opts = %{opts | blocklist: SourceBlocklist.from_domains(["blocked.example"])}

    r =
      SourceCheck.verify(
        %{
          "claim" => "c",
          "sources" => [
            %{"url" => "https://example.org/paywalled"},
            %{"domain" => "news.blocked.example"}
          ]
        },
        opts
      )

    assert r["confidence"] == "sources_may_not_work"

    assert [%{"status" => "paywall", "advisory_ok" => false}, %{"status" => "blocked"}] =
             r["results"]
  end

  test "a private URL never reaches the contract", %{opts: opts, seen: seen} do
    opts = %{opts | resolver: fn _ -> {:ok, [{10, 0, 0, 1}]} end}

    r =
      SourceCheck.verify(
        %{"claim" => "c", "sources" => [%{"url" => "https://intranet.example/x"}]},
        opts
      )

    assert [%{"status" => "error"}] = r["results"]
    assert Agent.get(seen, & &1) == []
  end

  test "cached/2 makes no chain calls", %{opts: opts, mock: mock} do
    r = SourceCheck.cached(%{"claim" => "c", "sources" => [%{"domain" => "example.org"}]}, opts)
    assert [%{"status" => "unchecked"}] = r["results"]
    assert Client.Mock.calls(mock) == []
  end
end
