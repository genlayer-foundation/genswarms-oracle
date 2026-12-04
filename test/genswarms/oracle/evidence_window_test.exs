defmodule Genswarms.Oracle.EvidenceWindowTest do
  use ExUnit.Case, async: true

  alias Genswarms.Oracle.EvidenceWindow, as: W

  @domains ["example.org"]
  def ok_gate(_url), do: {:ok, %{}}

  defp open(now \\ 1_000), do: W.open(now + 7 * 86_400, now)

  test "defaults: 7 days, 3 attempts, 5 min cooldown" do
    d = W.defaults()
    assert d.window_sec == 7 * 86_400
    assert d.max_attempts == 3
    assert d.cooldown_sec == 300
    assert W.deadline(100, nil) == 100 + 7 * 86_400
    assert W.config(window_sec: 60).window_sec == 60
    refute W.config(false).enabled
  end

  test "should_open? needs domains, an enabled window and a future deadline" do
    assert W.should_open?(@domains, 2_000, 1_000, nil)
    refute W.should_open?([], 2_000, 1_000, nil)
    refute W.should_open?(@domains, 1_000, 1_000, nil)
    refute W.should_open?(@domains, 2_000, 1_000, false)
  end

  test "accepts a URL under an accepted domain and records the attempt" do
    assert {:accept, w, 1} =
             W.submit_plan(
               open(),
               "https://www.news.example.org/x",
               "u1",
               1_000,
               nil,
               @domains,
               &__MODULE__.ok_gate/1
             )

    assert w["pending"]["url"] == "https://www.news.example.org/x"
    assert w["attempts_by_submitter"]["u1"]["count"] == 1
  end

  test "rejection codes" do
    w = open()

    assert {:reject, "domain_not_accepted", _} =
             W.submit_plan(
               w,
               "https://example.org.evil.test/x",
               "u1",
               1_000,
               nil,
               @domains,
               &__MODULE__.ok_gate/1
             )

    assert {:reject, "domain_not_accepted", _} =
             W.submit_plan(
               w,
               "http://example.org/x",
               "u1",
               1_000,
               nil,
               @domains,
               &__MODULE__.ok_gate/1
             )

    assert {:reject, "domain_not_accepted", _} =
             W.submit_plan(
               w,
               "https://u:p@example.org/x",
               "u1",
               1_000,
               nil,
               @domains,
               &__MODULE__.ok_gate/1
             )

    assert {:reject, "domain_not_accepted", _} =
             W.submit_plan(
               w,
               "https://example.org:8443/x",
               "u1",
               1_000,
               nil,
               @domains,
               &__MODULE__.ok_gate/1
             )

    assert {:reject, "no_accepted_domains", _} =
             W.submit_plan(
               w,
               "https://example.org/x",
               "u1",
               1_000,
               nil,
               [],
               &__MODULE__.ok_gate/1
             )

    assert {:reject, "url_rejected", _} =
             W.submit_plan(w, "https://example.org/x", "u1", 1_000, nil, @domains, fn _ ->
               {:error, "private"}
             end)

    assert {:reject, "window_closed", _} =
             W.submit_plan(
               w,
               "https://example.org/x",
               "u1",
               w["deadline_at"],
               nil,
               @domains,
               &__MODULE__.ok_gate/1
             )

    {:accept, w2, _} =
      W.submit_plan(w, "https://example.org/x", "u1", 1_000, nil, @domains, &__MODULE__.ok_gate/1)

    assert {:reject, "attempt_in_flight", _} =
             W.submit_plan(
               w2,
               "https://example.org/y",
               "u2",
               1_001,
               nil,
               @domains,
               &__MODULE__.ok_gate/1
             )
  end

  test "per-submitter limit and cooldown" do
    sub = fn w, who, now ->
      {:accept, w, n} =
        W.submit_plan(
          w,
          "https://example.org/#{now}",
          who,
          now,
          nil,
          @domains,
          &__MODULE__.ok_gate/1
        )

      {:undetermined, w} = W.apply_verdict(w, :undetermined, %{"attempt" => n}, "no", now)
      w
    end

    w = open() |> sub.("u1", 1_000)

    assert {:reject, "cooldown", _} =
             W.submit_plan(
               w,
               "https://example.org/a",
               "u1",
               1_100,
               nil,
               @domains,
               &__MODULE__.ok_gate/1
             )

    assert {:accept, _, _} =
             W.submit_plan(
               w,
               "https://example.org/a",
               "u2",
               1_100,
               nil,
               @domains,
               &__MODULE__.ok_gate/1
             )

    w = w |> sub.("u1", 1_400) |> sub.("u1", 1_800)

    assert {:reject, "submission_limit", _} =
             W.submit_plan(
               w,
               "https://example.org/a",
               "u1",
               5_000,
               nil,
               @domains,
               &__MODULE__.ok_gate/1
             )
  end

  test "verdicts credit the matching attempt only" do
    {:accept, w, 1} =
      W.submit_plan(
        open(),
        "https://example.org/x",
        "u1",
        1_000,
        nil,
        @domains,
        &__MODULE__.ok_gate/1
      )

    assert :noop = W.apply_verdict(w, :resolved, %{"attempt" => 2}, nil, 1_010)
    assert {:resolved, w2} = W.apply_verdict(w, :resolved, %{"attempt" => 1}, nil, 1_010)
    assert w2["resolved_by"]["submitter"] == "u1"
    assert w2["pending"] == nil
  end

  test "deadline defers while an attempt is in flight, bounded" do
    {:accept, w, _} =
      W.submit_plan(
        open(),
        "https://example.org/x",
        "u1",
        1_000,
        nil,
        @domains,
        &__MODULE__.ok_gate/1
      )

    {:defer, w, 1, d1} = W.deadline_plan(w, 10_000, nil)
    assert d1 == 10_600
    {:defer, w, 2, _} = W.deadline_plan(w, 10_600, nil)
    {:defer, w, 3, _} = W.deadline_plan(w, 11_200, nil)
    assert {:fire, %{"deadline_fired" => true}, true} = W.deadline_plan(w, 11_800, nil)
    assert {:fire, _, false} = W.deadline_plan(open(), 10_000, nil)
  end
end
