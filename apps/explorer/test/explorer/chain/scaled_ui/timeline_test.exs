defmodule Explorer.Chain.ScaledUi.TimelineTest do
  use ExUnit.Case, async: true

  alias Explorer.Chain.ScaledUi.Timeline

  describe "replay/1" do
    test "initializes from old zero and applies an immediate multiplier" do
      summary = Timeline.replay([updated(1, 1, 100, 0, 1_000, 100)])

      assert_decimal(summary.base_multiplier, 1_000)
      assert summary.pending_multiplier == nil
      assert summary.pending_effective_at == nil
      assert summary.timeline_status == "ok"
      assert summary.tainted_from_block == nil
    end

    test "rejects old zero after a trusted base exists" do
      summary =
        Timeline.replay([
          updated(1, 1, 100, 0, 1_000, 100),
          updated(2, 1, 200, 0, 2_000, 200)
        ])

      assert summary.timeline_status == "tainted"
      assert summary.tainted_from_block == 2
    end

    test "keeps a future multiplier pending" do
      summary =
        Timeline.replay([
          updated(1, 1, 100, 0, 1_000, 100),
          updated(2, 1, 200, 1_000, 2_000, 300)
        ])

      assert_decimal(summary.base_multiplier, 1_000)
      assert_decimal(summary.pending_multiplier, 2_000)
      assert_decimal(summary.pending_effective_at, 300)
      assert summary.timeline_status == "ok"
    end

    test "settles an expired pending multiplier before validating the next event" do
      summary =
        Timeline.replay([
          updated(1, 1, 100, 0, 1_000, 100),
          updated(2, 1, 200, 1_000, 2_000, 250),
          updated(3, 1, 300, 2_000, 3_000, 300)
        ])

      assert_decimal(summary.base_multiplier, 3_000)
      assert summary.pending_multiplier == nil
      assert summary.timeline_status == "ok"
    end

    test "accepts an adjacent updated and overwritten pair in either log order" do
      initial_events = [
        updated(1, 1, 100, 0, 1_000, 100),
        updated(2, 1, 200, 1_000, 2_000, 400)
      ]

      pairs = [
        [
          updated(3, 5, 300, 1_000, 3_000, 500, "updated-first"),
          overwritten(3, 6, 300, 2_000, 400, 3_000, 500, "updated-first")
        ],
        [
          overwritten(3, 5, 300, 2_000, 400, 3_000, 500, "overwritten-first"),
          updated(3, 6, 300, 1_000, 3_000, 500, "overwritten-first")
        ]
      ]

      for pair <- pairs do
        summary = Timeline.replay(initial_events ++ pair)

        assert_decimal(summary.base_multiplier, 1_000)
        assert_decimal(summary.pending_multiplier, 3_000)
        assert_decimal(summary.pending_effective_at, 500)
        assert summary.timeline_status == "ok"
      end
    end

    test "taints an isolated overwritten event" do
      summary =
        Timeline.replay([
          updated(1, 1, 100, 0, 1_000, 100),
          updated(2, 1, 200, 1_000, 2_000, 400),
          overwritten(3, 6, 300, 2_000, 400, 3_000, 500, "isolated")
        ])

      assert summary.timeline_status == "tainted"
      assert summary.tainted_from_block == 3
    end

    test "taints a malformed overwrite pair" do
      summary =
        Timeline.replay([
          updated(1, 1, 100, 0, 1_000, 100),
          updated(2, 1, 200, 1_000, 2_000, 400),
          updated(3, 5, 300, 1_000, 3_000, 500, "pair"),
          overwritten(3, 6, 300, 2_000, 400, 4_000, 500, "pair")
        ])

      assert summary.timeline_status == "tainted"
      assert summary.tainted_from_block == 3
    end

    test "taints an updated event whose old multiplier does not match the base" do
      summary =
        Timeline.replay([
          updated(1, 1, 100, 0, 1_000, 100),
          updated(7, 1, 200, 999, 2_000, 200)
        ])

      assert summary.timeline_status == "tainted"
      assert summary.tainted_from_block == 7
    end
  end

  describe "multiplier_at/4" do
    test "settles pending at and after its effective timestamp" do
      events = [
        updated(1, 1, 100, 0, 1_000, 100),
        updated(2, 1, 200, 1_000, 2_000, 300)
      ]

      assert_decimal(Timeline.multiplier_at(events, 3, 1, d(299)), 1_000)
      assert_decimal(Timeline.multiplier_at(events, 3, 1, d(300)), 2_000)
      assert_decimal(Timeline.multiplier_at(events, 3, 1, d(301)), 2_000)
    end

    test "uses log index granularity within a block" do
      events = [updated(5, 10, 500, 0, 2_000, 500)]

      assert Timeline.multiplier_at(events, 5, 10, d(500)) == nil
      assert_decimal(Timeline.multiplier_at(events, 5, 11, d(500)), 2_000)
    end

    test "returns nil once the replay prefix is tainted" do
      events = [
        updated(1, 1, 100, 0, 1_000, 100),
        updated(2, 1, 200, 999, 2_000, 200)
      ]

      assert Timeline.multiplier_at(events, 3, 1, d(300)) == nil
    end
  end

  describe "multipliers_at/2" do
    test "returns the multiplier of every point, whatever the order of events and points" do
      events = [
        overwritten(3, 6, 300, 2_000, 400, 3_000, 500, "overwrite"),
        updated(1, 1, 100, 0, 1_000, 100),
        updated(3, 5, 300, 1_000, 3_000, 500, "overwrite"),
        updated(2, 1, 200, 1_000, 2_000, 400),
        updated(7, 1, 700, 999, 4_000, 700)
      ]

      points = [
        {7, 2, d(700)},
        {1, 0, d(100)},
        {6, 1, d(600)},
        {1, 2, d(100)},
        {4, 1, d(499)},
        {2, 5, d(399)}
      ]

      multipliers = Timeline.multipliers_at(events, points)

      assert map_size(multipliers) == 6
      assert multipliers[{1, 0, d(100)}] == nil
      assert_decimal(multipliers[{1, 2, d(100)}], 1_000)
      assert_decimal(multipliers[{2, 5, d(399)}], 1_000)
      assert_decimal(multipliers[{4, 1, d(499)}], 1_000)
      assert_decimal(multipliers[{6, 1, d(600)}], 3_000)
      assert multipliers[{7, 2, d(700)}] == nil
    end

    @tag timeout: 10_000
    test "replays a long timeline once for all the points" do
      events = for block <- 1..20_000, do: updated(block, 1, block, min(block - 1, 1), 1, block)
      points = for log_index <- 1..2_000, do: {20_001, log_index, d(20_001)}

      multipliers = Timeline.multipliers_at(events, points)

      assert map_size(multipliers) == 2_000

      assert Enum.all?(multipliers, fn {_point, multiplier} ->
               Decimal.equal?(multiplier, d(1))
             end)
    end
  end

  describe "current_multiplier/2" do
    test "returns the base without pending state" do
      state = %{base_multiplier: d(1_000), pending_multiplier: nil, pending_effective_at: nil, timeline_status: "ok"}

      assert {:ok, multiplier} = Timeline.current_multiplier(state, d(500))
      assert_decimal(multiplier, 1_000)
    end

    test "returns pending at and after its effective timestamp" do
      state = %{
        base_multiplier: d(1_000),
        pending_multiplier: d(2_000),
        pending_effective_at: d(500),
        timeline_status: "ok"
      }

      assert {:ok, multiplier} = Timeline.current_multiplier(state, d(500))
      assert_decimal(multiplier, 2_000)
    end

    test "returns unknown for absent, unevaluated, empty, or tainted state" do
      assert Timeline.current_multiplier(nil, d(500)) == :unknown

      assert Timeline.current_multiplier(
               %{base_multiplier: d(1_000), pending_multiplier: nil, pending_effective_at: nil, timeline_status: nil},
               d(500)
             ) == :unknown

      assert Timeline.current_multiplier(
               %{base_multiplier: nil, pending_multiplier: nil, pending_effective_at: nil, timeline_status: "ok"},
               d(500)
             ) == :unknown

      assert Timeline.current_multiplier(
               %{
                 base_multiplier: d(1_000),
                 pending_multiplier: nil,
                 pending_effective_at: nil,
                 timeline_status: "tainted"
               },
               d(500)
             ) == :unknown
    end
  end

  describe "classify_events/2" do
    test "assigns active and pending to the events that own the replayed state" do
      events = [
        updated(1, 1, 100, 0, 1_000, 100),
        updated(2, 1, 200, 1_000, 2_000, 400),
        updated(3, 5, 300, 1_000, 3_000, 500, "overwrite"),
        overwritten(3, 6, 300, 2_000, 400, 3_000, 500, "overwrite")
      ]

      {pending_summary, pending_statuses} = Timeline.classify_events(events, d(499))

      assert pending_summary.timeline_status == "ok"

      assert pending_statuses == %{
               {1, 1} => "active",
               {2, 1} => "superseded",
               {3, 5} => "superseded",
               {3, 6} => "pending"
             }

      {active_summary, active_statuses} = Timeline.classify_events(events, d(500))

      assert active_summary.timeline_status == "ok"

      assert active_statuses == %{
               {1, 1} => "superseded",
               {2, 1} => "superseded",
               {3, 5} => "superseded",
               {3, 6} => "active"
             }
    end

    test "does not claim an active or pending owner for a tainted timeline" do
      events = [
        updated(1, 1, 100, 0, 1_000, 100),
        updated(2, 1, 200, 999, 2_000, 200)
      ]

      {summary, statuses} = Timeline.classify_events(events, d(300))

      assert summary.timeline_status == "tainted"
      assert statuses == %{{1, 1} => "superseded", {2, 1} => "superseded"}
    end
  end

  describe "summarize/4" do
    setup do
      events = [
        updated(1, 1, 100, 0, 1_000, 100),
        updated(2, 1, 200, 1_000, 2_000, 400),
        updated(3, 5, 300, 1_000, 3_000, 500, "overwrite"),
        overwritten(3, 6, 300, 2_000, 400, 3_000, 500, "overwrite")
      ]

      %{events: events}
    end

    test "resumes an intact timeline from its last events", %{events: events} do
      summary = Timeline.replay(events)

      assert Timeline.summarize(events, false, %{timeline_status: "ok"}, {4, 0}) == summary
      assert Timeline.summarize(events, false, %{timeline_status: "tainted", tainted_from_block: 4}, {4, 0}) == summary

      # without the event that has set the active multiplier only its position is unknown
      assert Timeline.summarize(Enum.drop(events, 2), false, %{timeline_status: "ok"}, {4, 0}) ==
               %{summary | base_source: nil}
    end

    test "does not trust events after the timeline is broken or without a state", %{events: events} do
      state = %{timeline_status: "tainted", tainted_from_block: 4}

      assert %{timeline_status: "tainted", tainted_from_block: 4} = Timeline.summarize(events, false, state, {4, 1})
      assert %{timeline_status: "tainted"} = Timeline.summarize(events, false, nil, {4, 0})
      assert Timeline.summarize(events, true, nil, {4, 0}) == Timeline.replay(events)
    end
  end

  defp updated(block, log_index, timestamp, old, new, effective_at, transaction_hash \\ "tx") do
    %{
      block_number: block,
      log_index: log_index,
      block_timestamp: d(timestamp),
      transaction_hash: transaction_hash,
      event_type: "updated",
      old_multiplier: d(old),
      new_multiplier: d(new),
      effective_at: d(effective_at)
    }
  end

  defp overwritten(block, log_index, timestamp, old_pending, old_effective_at, new, effective_at, transaction_hash) do
    %{
      block_number: block,
      log_index: log_index,
      block_timestamp: d(timestamp),
      transaction_hash: transaction_hash,
      event_type: "overwritten",
      overwritten_multiplier: d(old_pending),
      overwritten_effective_at: d(old_effective_at),
      new_multiplier: d(new),
      effective_at: d(effective_at)
    }
  end

  defp assert_decimal(actual, expected), do: assert(Decimal.equal?(actual, d(expected)))
  defp d(value), do: Decimal.new(value)
end
