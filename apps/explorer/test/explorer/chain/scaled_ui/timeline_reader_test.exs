# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.ScaledUi.TimelineReaderTest do
  use Explorer.DataCase, async: false

  alias Explorer.Chain.Import
  alias Explorer.Chain.ScaledUi.{Annotator, Reader, Reorg, Timeline, TimelineReader, TokenState}
  alias Explorer.Chain.ScaledUiMultiplierUpdate

  @blocks 30

  setup do
    miner = insert(:address)

    blocks =
      Map.new(1..(@blocks + 1), fn number ->
        block = insert(:block, number: number, miner: miner, timestamp: DateTime.from_unix!(number * 10))
        {number, {block, :transaction |> insert() |> with_block(block)}}
      end)

    %{token: insert(:address), blocks: blocks}
  end

  describe "a token with many events" do
    setup %{token: token, blocks: blocks} do
      # ten updates in each block, from 1 to 2, from 2 to 3 and so on
      events =
        for number <- 1..@blocks, index <- 1..10 do
          multiplier = (number - 1) * 10 + index
          updated(token, blocks[number], index, multiplier - 1, multiplier, number * 10)
        end

      insert_events(events)
      rebuild(token, 1)

      %{events: events}
    end

    test "is processed without reading all its events", %{token: token, blocks: blocks} do
      head = @blocks + 1
      {block, _transaction} = blocks[head]
      insert_events([updated(token, blocks[head], 1, 300, 400, head * 10)])

      batch = %{updates: [], capability_rows: [], block_timestamps: %{head => block.timestamp}}
      point = {head, 5, Decimal.new(head * 10)}

      # one replay of all the events would read more than 300 of them
      assert_few_rows(fn ->
        rebuild(token, head)

        assert [%{ui_multiplier: multiplier}] = Annotator.annotate([transfer(token, block, 5)], batch)
        assert Decimal.equal?(multiplier, 400)

        assert [{_token_point, multiplier}] =
                 Repo |> TimelineReader.multipliers_at([{token.hash, point}]) |> Map.to_list()

        assert Decimal.equal?(multiplier, 400)

        assert {[{%{log_index: 1}, "active"} | superseded], "ok"} =
                 Reader.multiplier_updates_page(Repo, token.hash, nil, 51)

        assert length(superseded) == 50
        assert Enum.all?(superseded, &match?({_event, "superseded"}, &1))

        {:ok, _} = Reorg.rollback(Repo, [{head, block.hash}], [])
      end)

      assert %{timeline_status: "ok", capability_block: 1, base_multiplier: base_multiplier} =
               Repo.get!(TokenState, token.hash)

      assert Decimal.equal?(base_multiplier, 300)
    end

    test "is not replayed when an older block has no new events", %{token: token} do
      state = Repo.get!(TokenState, token.hash)

      assert_few_rows(fn -> import_updates(token, 1, []) end, 5)

      assert Repo.get!(TokenState, token.hash) == state
    end

    test "is replayed only until the events after new or removed ones fit", %{token: token, blocks: blocks} do
      state = Repo.get!(TokenState, token.hash)

      # block 2 starts with the change from 10 to 11
      new_updates = [updated(token, blocks[2], 0, 10, 10, 20)]
      assert_few_rows(fn -> import_updates(token, 2, new_updates) end)
      assert Repo.get!(TokenState, token.hash) == state

      # the events of block 2 are missing for the ones of block 3
      {block, _transaction} = blocks[2]
      orphan = block |> Ecto.Changeset.change(consensus: false) |> Repo.update!()
      assert_few_rows(fn -> Reorg.rollback(Repo, [{2, block.hash}], []) end)

      assert %{timeline_status: "tainted", tainted_from_block: 3, capability_block: 1} =
               Repo.get!(TokenState, token.hash)

      # and complete the timeline again
      orphan |> Ecto.Changeset.change(consensus: true) |> Repo.update!()
      import_updates(token, 2, for(index <- 1..10, do: updated(token, blocks[2], index, 9 + index, 10 + index, 20)))

      assert %{timeline_status: "ok", tainted_from_block: nil} = repaired = Repo.get!(TokenState, token.hash)
      assert Decimal.equal?(repaired.base_multiplier, state.base_multiplier)
    end

    test "is not read to its end when one block has more events than a page", %{token: token, blocks: blocks} do
      state = Repo.get!(TokenState, token.hash)
      new_updates = for index <- 11..160, do: updated(token, blocks[2], index, 20, 20, 20)

      rows = count_rows(fn -> import_updates(token, 2, new_updates) end)

      # the inserted ones, the 160 events of the block, a page after them and the last 10 before it
      assert Enum.sum(rows) <= 150 + 160 + 100 + 10 + 5
      assert Repo.get!(TokenState, token.hash) == state
    end

    test "is replayed over all the new events of a batch", %{token: token, blocks: blocks} do
      new_updates = [updated(token, blocks[2], 0, 10, 10, 20), updated(token, blocks[31], 1, 300, 400, 310)]
      import_updates(token, 2, new_updates)

      assert %{timeline_status: "ok", base_multiplier: base_multiplier} = Repo.get!(TokenState, token.hash)
      assert Decimal.equal?(base_multiplier, 400)
    end

    test "is repaired when a batch is imported again", %{token: token, blocks: blocks} do
      update = updated(token, blocks[31], 1, 300, 400, 310)
      insert_events([update])

      import_updates(token, 31, [update])

      assert Decimal.equal?(Repo.get!(TokenState, token.hash).base_multiplier, 400)
    end

    test "continues in the import batch after the persisted events", %{token: token, blocks: blocks} do
      {block, _transaction} = blocks[31]
      update = %{updated(token, blocks[31], 3, 300, 400, 310) | token_contract_address_hash: to_string(token.hash)}
      batch = %{updates: [update], capability_rows: [], block_timestamps: %{31 => block.timestamp}}

      transfers = Annotator.annotate([transfer(token, block, 2), transfer(token, block, 4)], batch)

      assert Enum.map(transfers, &Decimal.to_integer(&1.ui_multiplier)) == [300, 400]
    end

    test "has the same multipliers as a replay of all its events", %{token: token, events: events} do
      points = for number <- 1..(@blocks + 1), index <- [0, 11], do: {number, index, Decimal.new(number * 10)}

      multipliers = TimelineReader.multipliers_at(Repo, Enum.map(points, &{token.hash, &1}))

      for {point, multiplier} <- Timeline.multipliers_at(events, points) do
        assert_equal(multipliers[{to_string(token.hash), point}], multiplier)
      end
    end

    test "is unknown from the block of an event that breaks the timeline on", %{token: token, blocks: blocks} do
      insert_events([updated(token, blocks[20], 50, 777, 778, 200)])
      rebuild(token, 20)

      assert %{timeline_status: "tainted", tainted_from_block: 20} = Repo.get!(TokenState, token.hash)

      points = for number <- [19, 20, 21], do: {number, 60, Decimal.new(number * 10)}
      multipliers = TimelineReader.multipliers_at(Repo, Enum.map(points, &{token.hash, &1}))

      assert [%Decimal{} = known, nil, nil] = Enum.map(points, &multipliers[{to_string(token.hash), &1}])
      assert Decimal.equal?(known, 190)

      # a later event does not repair it, but the removal of the block does
      insert_events([updated(token, blocks[31], 1, 300, 400, 310)])
      rebuild(token, 31)

      assert %{timeline_status: "tainted", tainted_from_block: 20} = Repo.get!(TokenState, token.hash)
      assert {[_ | _] = page, "tainted"} = Reader.multiplier_updates_page(Repo, token.hash, nil, 51)
      assert Enum.all?(page, &match?({_event, "superseded"}, &1))

      block_hashes = for number <- 20..31, {block, _transaction} = blocks[number], do: {number, block.hash}
      {:ok, _} = Reorg.rollback(Repo, block_hashes, [])

      assert %{timeline_status: "ok", base_multiplier: base_multiplier} = Repo.get!(TokenState, token.hash)
      assert Decimal.equal?(base_multiplier, 190)
    end

    test "is unknown when its state is missing", %{token: token} do
      Repo.delete_all(TokenState)

      assert %{timeline_status: "tainted"} =
               Repo |> TimelineReader.summaries_before([{token.hash, {20, 0}}]) |> Map.values() |> hd()
    end

    test "pages its events and marks the active one before a pending one", %{token: token, blocks: blocks} do
      insert_events([updated(token, blocks[31], 1, 300, 400, 100_000)])
      rebuild(token, 31)

      assert {first_page, "ok"} = Reader.multiplier_updates_page(Repo, token.hash, nil, 3)

      assert Enum.map(first_page, fn {event, status} -> {event.block_number, event.log_index, status} end) ==
               [{31, 1, "pending"}, {30, 10, "active"}, {30, 9, "superseded"}]

      assert {second_page, "ok"} = Reader.multiplier_updates_page(Repo, token.hash, {30, 9}, 9)

      assert Enum.map(second_page, fn {event, _status} -> {event.block_number, event.log_index} end) ==
               Enum.map(8..1//-1, &{30, &1}) ++ [{29, 10}]
    end
  end

  test "a removed block does not raise a capability block that was found meanwhile", %{token: token} do
    rebuild(token, 5)
    rows = [%{token_contract_address_hash: token.hash, capability_block: 10}]

    assert {:ok, []} = TokenState.replace_capabilities(Repo, [token.hash], rows, changed_blocks: {20, 20})
    assert Repo.get!(TokenState, token.hash).capability_block == 5

    assert {:ok, []} = TokenState.replace_capabilities(Repo, [token.hash], rows, changed_blocks: {5, 5})
    assert Repo.get!(TokenState, token.hash).capability_block == 10
  end

  test "replays overwrite pairs across the pages of a long timeline", %{token: token, blocks: blocks} do
    # a single event comes first, so a page of 100 or 1,000 events always ends between the events of a pair
    overwrites =
      Enum.flat_map(1..1_200, fn index ->
        [
          token
          |> updated(blocks[1], index * 2, 0, index + 1, 1_000 + index)
          |> Map.merge(%{
            event_type: "overwritten",
            old_multiplier: nil,
            overwritten_multiplier: Decimal.new(index),
            overwritten_effective_at: Decimal.new(999 + index)
          }),
          updated(token, blocks[1], index * 2 + 1, 0, index + 1, 1_000 + index)
        ]
      end)

    events = [updated(token, blocks[1], 0, 0, 1, 1_000) | overwrites]
    insert_events(events)
    rebuild(token, 1)

    state = Repo.get!(TokenState, token.hash)
    summary = Timeline.replay(events)

    assert %{timeline_status: "ok", base_multiplier: nil} = state
    assert Decimal.equal?(state.pending_multiplier, 1_201)
    assert_equal(state.pending_multiplier, summary.pending_multiplier)
    assert_equal(state.pending_effective_at, summary.pending_effective_at)
  end

  defp assert_equal(nil, expected), do: assert(is_nil(expected))
  defp assert_equal(value, expected), do: assert(Decimal.equal?(value, expected))

  defp rebuild(token, block_number) do
    assert {:ok, [_]} =
             TokenState.rebuild(Repo, [%{token_contract_address_hash: token.hash, capability_block: block_number}])
  end

  defp import_updates(token, block_number, updates) do
    token_hash = to_string(token.hash)

    assert {:ok, multi} =
             Import.all_single_multi(
               [Import.Runner.ScaledUiMultiplierUpdates, Import.Runner.ScaledUiTokenStates],
               %{
                 scaled_ui_multiplier_updates: %{
                   params: Enum.map(updates, &%{&1 | token_contract_address_hash: token_hash})
                 },
                 scaled_ui_token_states: %{
                   params: [%{token_contract_address_hash: token_hash, capability_block: block_number}]
                 }
               }
             )

    assert {:ok, _} = Repo.transaction(multi)
  end

  defp assert_few_rows(function, limit \\ 200) do
    rows = count_rows(function)

    assert Enum.max(rows) <= 100
    assert Enum.sum(rows) <= limit
  end

  defp count_rows(function) do
    parent = self()
    handler_id = "scaled-ui-timeline-reader-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(handler_id, Repo.config()[:telemetry_prefix] ++ [:query], &__MODULE__.handle_query/4, parent)

    function.()
    :telemetry.detach(handler_id)

    fn ->
      receive do
        {:rows, rows} -> rows
      after
        0 -> nil
      end
    end
    |> Stream.repeatedly()
    |> Enum.take_while(& &1)
  end

  def handle_query(_event, _measurements, %{result: {:ok, %{num_rows: rows}}}, pid), do: send(pid, {:rows, rows || 0})
  def handle_query(_event, _measurements, _metadata, _pid), do: :ok

  defp transfer(token, block, log_index) do
    %{
      amount: Decimal.new(1),
      block_hash: to_string(block.hash),
      block_number: block.number,
      log_index: log_index,
      token_contract_address_hash: to_string(token.hash),
      token_type: "ERC-20",
      ui_value: Decimal.new(1)
    }
  end

  defp updated(token, {block, transaction}, log_index, old_multiplier, new_multiplier, effective_at) do
    %{
      token_contract_address_hash: token.hash,
      transaction_hash: transaction.hash,
      block_hash: block.hash,
      block_number: block.number,
      block_timestamp: block.timestamp |> DateTime.to_unix() |> Decimal.new(),
      log_index: log_index,
      event_type: "updated",
      old_multiplier: Decimal.new(old_multiplier),
      new_multiplier: Decimal.new(new_multiplier),
      effective_at: Decimal.new(effective_at),
      overwritten_multiplier: nil,
      overwritten_effective_at: nil
    }
  end

  defp insert_events(events) do
    timestamps = %{inserted_at: DateTime.utc_now(), updated_at: DateTime.utc_now()}

    events
    |> Enum.map(&Map.merge(&1, timestamps))
    |> Enum.chunk_every(1_000)
    |> Enum.each(&Repo.insert_all(ScaledUiMultiplierUpdate, &1))
  end
end
