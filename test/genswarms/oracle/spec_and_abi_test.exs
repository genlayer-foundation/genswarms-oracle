defmodule Genswarms.Oracle.SpecAndAbiTest do
  use ExUnit.Case, async: true

  alias Genswarms.Oracle.{EvidenceProxy, IntelligentOracle, SourceBlocklist}
  alias Genswarms.Oracle.EvidenceReader.Sorsa
  alias Genswarms.Oracle.Spec.Neutral

  @base %{
    "id" => "m-1",
    "kind" => "web",
    "title" => "T",
    "description" => "D",
    "outcomes" => ["Yes", "No"],
    "rules" => ["R"],
    "resolution_date" => "2030-01-01",
    "sources" => %{"domains" => ["Example.org"]}
  }

  test "a web spec normalizes and maps to create_oracle params without an owner" do
    assert {:ok, s} = Neutral.normalize(@base)
    assert s["sources"]["domains"] == ["example.org"]
    assert {:ok, "web", p} = Neutral.create_params(s, %{})
    refute Map.has_key?(p, "owner")
    assert p["prediction_market_id"] == "m-1"
    assert p["data_source_domains"] == ["example.org"]
    assert {"create_oracle", ["web", ^p]} = IntelligentOracle.create_call("web", p)
    assert Neutral.initial_evidence_url(s) == {:ok, "https://example.org/"}
    assert Neutral.strategy(s) == Genswarms.Oracle.Strategy.EndDate
  end

  test "validation errors are field-scoped" do
    assert {:error, errs} =
             Neutral.normalize(Map.merge(@base, %{"outcomes" => ["Only"], "kind" => "nope"}))

    fields = Enum.map(errs, & &1["field"])
    assert "kind" in fields
    assert "outcomes" in fields
  end

  test "deny-listed source domains are rejected at intake" do
    bl = SourceBlocklist.from_domains(["example.org"])
    assert {:error, [%{"field" => "sources"} | _]} = Neutral.normalize(@base, blocklist: bl)
  end

  test "tweet_proxy needs an evidence proxy and gets the template" do
    raw =
      Map.merge(Map.delete(@base, "sources"), %{
        "kind" => "tweet_proxy",
        "target_handle" => "someaccount",
        "no_event_outcome" => "No"
      })

    assert {:ok, s} = Neutral.normalize(raw)
    assert s["no_event_sentinel"] == "no-event"
    assert {:error, :evidence_proxy_url_not_configured} = Neutral.create_params(s, %{})

    assert {:ok, "tweet_proxy", p} =
             Neutral.create_params(s, %{evidence_proxy_url: "https://proxy.example.net/"})

    assert p["evidence_proxy_url"] == "https://proxy.example.net/by-url?url={url}"
    assert p["target_handle"] == "someaccount"
  end

  test "interpret: resolved / void / undetermined / pending" do
    base = %{"potential_outcomes" => ["Yes", "No"], "attempts" => []}

    assert {:resolved, %{outcome: "No", outcome_index: 1}} =
             IntelligentOracle.interpret(
               Map.merge(base, %{"status" => "Resolved", "outcome" => "No", "outcome_code" => 2}),
               "k"
             )

    assert {:void, _} = IntelligentOracle.interpret(Map.merge(base, %{"status" => "Void"}), "k")
    assert :pending = IntelligentOracle.interpret(Map.put(base, "status", "Active"), "k")

    att = %{
      "attempt_key" => "k",
      "status" => "undetermined",
      "outcome" => "UNDETERMINED",
      "analysis" => "{}"
    }

    assert {:undetermined, _} =
             IntelligentOracle.interpret(
               Map.merge(base, %{"status" => "Active", "attempts" => [att]}),
               "k"
             )

    # Error is retryable, not terminal
    assert {:undetermined, _} =
             IntelligentOracle.interpret(
               Map.merge(base, %{
                 "status" => "Error",
                 "attempts" => [%{att | "status" => "error"}]
               }),
               "k"
             )
  end

  test "find_created scans the registry newest first for (market id, owner)" do
    reg = [
      %{"address" => "0xa", "prediction_market_id" => "m-1", "owner" => "0xOTHER"},
      %{"address" => "0xb", "prediction_market_id" => "m-1", "owner" => "0xME"},
      %{"address" => "0xc", "prediction_market_id" => "m-2", "owner" => "0xme"}
    ]

    read = fn
      "get_oracle_count", [] -> {:ok, length(reg)}
      "get_oracle", [i] -> {:ok, Enum.at(reg, i)}
    end

    assert {:ok, "0xb"} = IntelligentOracle.find_created(read, "m-1", "0xme")
    assert :not_found = IntelligentOracle.find_created(read, "m-9", "0xme")
  end

  test "evidence proxy keys and conflict handling" do
    assert EvidenceProxy.key_for("https://x.com/someone/status/123") == "x-123"
    assert "u-" <> h = EvidenceProxy.key_for("https://example.org/a")
    assert byte_size(h) == 32

    cfg = %{
      url: "https://proxy.example.net",
      write_token: "t",
      http: fn :put, _, _ -> {:ok, %{status: 409, body: ""}} end
    }

    assert {:error, :conflict} = EvidenceProxy.register(cfg, "https://x.com/a/status/1", "x")

    assert {:error, :evidence_proxy_not_configured} =
             EvidenceProxy.register(%{}, "https://x.com/a/status/1", "x")
  end

  test "Sorsa reader paginates until it reaches the anchor, else reports truncation" do
    page = fn ids, cursor ->
      body = %{
        "tweets" =>
          Enum.map(
            ids,
            &%{"id" => &1, "text" => "t#{&1}", "created_at" => "2030-01-01T00:00:00Z"}
          ),
        "next_cursor" => cursor
      }

      {:ok, %{status: 200, body: Jason.encode!(body)}}
    end

    http = fn :post, "https://sorsa.test/v3/user-tweets", opts ->
      assert {"ApiKey", "k"} in opts[:headers]

      case Jason.decode!(opts[:body]) do
        %{"next_cursor" => "c2"} -> page.([7, 6], nil)
        _ -> page.([10, 9, 8], "c2")
      end
    end

    o = [api_key: "k", base_url: "https://sorsa.test", http: http]
    assert {:ok, items} = Sorsa.find(%{"handle" => "@acct", "after_id" => "6"}, o)
    assert Enum.map(items, & &1["id"]) == ~w(10 9 8 7 6)
    assert hd(items)["url"] == "https://x.com/acct/status/10"

    assert {:error, {:unavailable, :window_truncated}} =
             Sorsa.find(%{"handle" => "acct", "after_id" => "2"}, o)

    assert {:error, :sorsa_api_key_missing} = Sorsa.find(%{"handle" => "acct"}, [])

    busy = fn _, _, _ -> {:ok, %{status: 429, body: ""}} end

    assert {:error, {:unavailable, {:http, 429}}} =
             Sorsa.find(%{"handle" => "acct"}, Keyword.put(o, :http, busy))
  end
end
