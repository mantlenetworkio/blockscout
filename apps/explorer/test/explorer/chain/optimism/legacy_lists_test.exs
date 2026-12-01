defmodule Explorer.Chain.Optimism.LegacyListsTest do
  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  if @chain_type == :optimism do
    use Explorer.DataCase, async: false

    import Explorer.OptimismLegacyBridgeFixtures

    alias Explorer.Application.Constants
    alias Explorer.Chain.Cache.BackgroundMigrations
    alias Explorer.Chain.Optimism.{Deposit, LegacyBridgeTransfer, OutputRoot, Withdrawal, WithdrawalEvent}
    alias Explorer.{PagingOptions, QueryPlanHelper, Repo}

    # v2 withdrawal nonces carry version 1 in their top two bytes
    @v2_nonce Bitwise.bsl(1, 240)

    setup do
      configure_legacy_bridges("sepolia")
      :ok
    end

    describe "deposits" do
      test "v1 deposits follow the v2 ones, and only once the backfill is validated" do
        for block_number <- [5_000_002, 5_000_001], do: insert(:op_deposit, l1_block_number: block_number)
        newer = insert_legacy(:deposit, :eth, %{block_number: 4_000_002})
        older = insert_legacy(:deposit, :mnt, %{block_number: 4_000_001})

        assert Enum.map(Deposit.list(), & &1.is_legacy) == [false, false]
        assert Deposit.count() == 2

        Constants.set_constant_value(LegacyBridgeTransfer.validated_constant(), "false")
        assert Deposit.count() == 2

        validate_legacy()

        assert [%{l1_block_number: 5_000_002}, %{l1_block_number: 5_000_001}, first_v1, second_v1] = Deposit.list()
        assert {first_v1.is_legacy, first_v1.message_hash} == {true, newer.message_hash}
        assert {second_v1.is_legacy, second_v1.message_hash} == {true, older.message_hash}
        assert Deposit.count() == 4

        # the home page lists v2 deposits only
        assert Enum.map(Deposit.list(legacy?: false), & &1.is_legacy) == [false, false]
      end

      test "a v1 deposit's L2 transaction is the one that relayed it, with that transaction's gas limit" do
        validate_legacy()
        relay_transaction = :transaction |> insert(gas: Decimal.new(200_000)) |> with_block()
        relayed = insert_legacy(:deposit, :eth, %{block_number: 3})
        failed = insert_legacy(:deposit, :mnt, %{block_number: 2})
        insert_legacy(:deposit, :erc20, %{block_number: 1})

        insert(:op_message_relay,
          message_hash: relayed.message_hash,
          chain: :l2,
          transaction_hash: relay_transaction.hash
        )

        insert(:op_message_relay, message_hash: failed.message_hash, chain: :l2, event_type: :FailedRelayedMessage)

        assert [relayed_item, failed_item, pending_item] = Deposit.list()

        assert relayed_item.l2_transaction_hash == relay_transaction.hash
        assert Decimal.equal?(relayed_item.l2_transaction_gas_limit, 200_000)
        assert {relayed_item.relay_status, relayed_item.relay_transaction_hash} == {:relayed, relay_transaction.hash}

        assert {relayed_item.l1_transaction_hash, relayed_item.l1_block_number, relayed_item.l1_block_timestamp} ==
                 {relayed.transaction_hash, relayed.block_number, relayed.timestamp}

        # v1 rows store no L1 origin, and the v2 messenger cannot replay a v0 message
        assert %{l1_transaction_origin: nil, msg_data: nil, msg_target_address_hash: nil} = relayed_item
        assert relayed_item.message_hash == relayed.message_hash

        assert %{relay_status: :failed, l2_transaction_hash: nil, l2_transaction_gas_limit: nil} = failed_item
        assert %{relay_status: nil, l2_transaction_hash: nil, relay_transaction_hash: nil} = pending_item
      end

      test "pages through the v2 deposits and then the v1 ones without repeating or skipping one" do
        validate_legacy()
        v2 = for block_number <- 5_000_001..5_000_003, do: insert(:op_deposit, l1_block_number: block_number)

        # two v1 deposits in one L1 block, ordered by their v0 message hash
        v1 =
          for {name, block_number} <- [eth: 4_000_002, mnt: 4_000_002, erc20: 4_000_001, message: 4_000_000],
              do: insert_legacy(:deposit, name, %{block_number: block_number})

        v2_ties =
          v2
          |> Enum.sort_by(&{&1.l1_block_number, &1.l2_transaction_hash.bytes}, :desc)
          |> Enum.map(& &1.l2_transaction_hash)

        v1_ties = v1 |> Enum.sort_by(&{&1.block_number, &1.message_hash.bytes}, :desc) |> Enum.map(& &1.message_hash)

        assert deposit_pages(nil, 2) == v2_ties ++ v1_ties
        assert deposit_pages(nil, 3) == v2_ties ++ v1_ties
      end

      test "a page that v2 deposits above the legacy range fill does not read v1 ones" do
        validate_legacy()
        previous = Application.get_env(:indexer, Indexer.Fetcher.Optimism.LegacyBridge)

        Application.put_env(
          :indexer,
          Indexer.Fetcher.Optimism.LegacyBridge,
          Keyword.merge(previous || [], l1_end_block: 4_100_000)
        )

        on_exit(fn -> Application.put_env(:indexer, Indexer.Fetcher.Optimism.LegacyBridge, previous) end)
        for block_number <- 5_000_001..5_000_003, do: insert(:op_deposit, l1_block_number: block_number)
        insert_legacy(:deposit, :eth, %{block_number: 4_000_000})

        assert legacy_table_queries(fn -> Deposit.list(paging_options: %PagingOptions{page_size: 3}) end) == 0
        assert legacy_table_queries(fn -> Deposit.list(paging_options: %PagingOptions{page_size: 4}) end) == 1
      end

      test "an address sees the v1 deposits it sent or received once the transfers are backfilled, each once" do
        validate_legacy()
        address = address_hash()
        sent = insert_legacy(:deposit, :eth, %{transfer_from_address_hash: address, block_number: 3})
        received = insert_legacy(:deposit, :mnt, %{transfer_to_address_hash: address, block_number: 2})

        own =
          insert_legacy(:deposit, :message, %{
            transfer_from_address_hash: address,
            transfer_to_address_hash: address,
            block_number: 1
          })

        insert_legacy(:deposit, :erc20, %{block_number: 4})

        # until then an address matches the L1 origin, which v1 deposits do not store
        assert Deposit.list(address_hash: address) == []
        assert Deposit.count(address_hash: address) == 0

        BackgroundMigrations.set_optimism_deposit_transfers_finished(true)
        on_exit(fn -> BackgroundMigrations.set_optimism_deposit_transfers_finished(false) end)

        assert Enum.map(Deposit.list(address_hash: address), & &1.message_hash) ==
                 [sent.message_hash, received.message_hash, own.message_hash]

        assert Deposit.count(address_hash: address) == 3
      end

      test "a page of v1 deposits and their counts read indexes" do
        validate_legacy()
        insert_unrelated_legacy(1_000)
        address = address_hash()
        paging_options = %PagingOptions{page_size: 51, key: {500, transaction_hash()}}

        page_plan =
          QueryPlanHelper.plan("mantle_legacy_bridge_transfers", fn -> Deposit.list(paging_options: paging_options) end)

        # the page key is part of the index condition, so the scan starts right at it
        assert page_plan =~
                 ~r/mantle_legacy_bridge_deposits_block_index[^\n]*\n\s*Index Cond: [^\n]*ROW\(block_number, message_hash\) < ROW/

        count_plan = QueryPlanHelper.plan("mantle_legacy_bridge_transfers", fn -> Deposit.count() end)
        assert count_plan =~ "mantle_legacy_bridge_transfers_pkey"

        BackgroundMigrations.set_optimism_deposit_transfers_finished(true)
        on_exit(fn -> BackgroundMigrations.set_optimism_deposit_transfers_finished(false) end)

        address_count_plan =
          QueryPlanHelper.plan("mantle_legacy_bridge_transfers", fn -> Deposit.count(address_hash: address) end)

        assert address_count_plan =~ "mantle_legacy_bridge_deposits_from_index"
        assert address_count_plan =~ "mantle_legacy_bridge_deposits_to_index"
        # each side is counted from its own index, not through a BitmapOr that reads a table page per deposit
        refute address_count_plan =~ "BitmapOr"
      end
    end

    describe "withdrawals" do
      test "v1 withdrawals follow the v2 ones, and only once the backfill is validated" do
        v2 = for nonce <- [2, 1], do: insert_v2_withdrawal(nonce)
        insert_legacy(:withdrawal, :eth, %{nonce: 100_001})
        insert_legacy(:withdrawal, :mnt, %{nonce: 100_000})

        assert nonces(Withdrawal.list()) == nonces(v2)
        assert Withdrawal.count() == 2

        validate_legacy()

        assert nonces(Withdrawal.list()) == nonces(v2) ++ [100_001, 100_000]
        assert Enum.map(Withdrawal.list(), & &1.is_legacy) == [false, false, true, true]
        assert Withdrawal.count() == 4
      end

      test "a v1 withdrawal carries its sender and timestamp, and its status from a v1 relay or its migrated identity" do
        validate_legacy()
        Constants.set_constant_value(OutputRoot.finalization_period_constant(), "3600")
        # every v2 output root covers the pre-Bedrock blocks
        insert(:op_output_root, l2_block_number: 1_000_000_000)
        sender = insert(:address)
        l2_transaction = :transaction |> insert(from_address: sender) |> with_block()

        relayed = insert_legacy(:withdrawal, :eth, %{nonce: 100_003, transaction_hash: l2_transaction.hash})
        proven = insert_legacy(:withdrawal, :mnt, %{nonce: 100_002})
        unproven = insert_legacy(:withdrawal, :erc20, %{nonce: 100_001})
        relay_failed = insert_legacy(:withdrawal, :eth_mainnet, %{nonce: 100_000})

        v1_relay = insert(:op_message_relay, message_hash: relayed.message_hash, chain: :l1)
        # the v2 messenger keeps no record of a v1-era failure: the withdrawal is proven and finalized anew
        insert(:op_message_relay, message_hash: unproven.message_hash, chain: :l1, event_type: :FailedRelayedMessage)
        insert_withdrawal_event(proven.migrated_withdrawal_hash, :WithdrawalProven, -600)
        finalization = insert_withdrawal_event(relay_failed.migrated_withdrawal_hash, :WithdrawalFinalized, -60)

        insert(:op_message_relay,
          message_hash: relay_failed.migrated_message_hash,
          chain: :l1,
          event_type: :FailedRelayedMessage
        )

        assert [relayed_item, proven_item, unproven_item, relay_failed_item] =
                 Withdrawal.with_statuses(Withdrawal.list(), [])

        assert {relayed_item.from, relayed_item.l2_transaction_hash, relayed_item.l2_timestamp} ==
                 {sender.hash, l2_transaction.hash, relayed.timestamp}

        # in the v1 era the L1 relay was the finalization
        assert {relayed_item.status, relayed_item.l1_transaction_hash, relayed_item.relay_transaction_hash} ==
                 {"Relayed", v1_relay.transaction_hash, v1_relay.transaction_hash}

        # otherwise it goes by the identity the migration gave it
        assert {relayed_item.hash, relayed_item.message_hash} ==
                 {relayed.migrated_withdrawal_hash, relayed.migrated_message_hash}

        # a v1 withdrawal has no MessagePassed log, so nothing to claim it with
        assert {relayed_item.msg_log_sender_address_hash, relayed_item.msg_log_target_address_hash,
                relayed_item.msg_log_data} == {nil, nil, nil}

        refute Map.has_key?(relayed_item, :legacy_message_hash)

        assert %{status: "In challenge period", challenge_period_end: %DateTime{}} = proven_item
        assert %{status: "Ready to prove", relay_status: nil, from: nil} = unproven_item

        assert {relay_failed_item.status, relay_failed_item.l1_transaction_hash} ==
                 {"Relay failed", finalization.l1_transaction_hash}
      end

      test "pages through the v2 withdrawals and then the v1 ones without repeating or skipping one" do
        validate_legacy()
        v2 = for nonce <- 1..3, do: insert_v2_withdrawal(nonce)

        for {name, nonce} <- [eth: 100_002, mnt: 100_001, erc20: 100_000],
            do: insert_legacy(:withdrawal, name, %{nonce: nonce})

        expected = Enum.sort(nonces(v2), :desc) ++ [100_002, 100_001, 100_000]
        assert withdrawal_pages(nil, 2) == expected
        assert withdrawal_pages(nil, 4) == expected
      end

      test "a page that v2 withdrawals fill does not read v1 ones" do
        validate_legacy()
        for nonce <- 1..3, do: insert_v2_withdrawal(nonce)
        insert_legacy(:withdrawal, :eth, %{nonce: 100_000})

        assert legacy_table_queries(fn -> Withdrawal.list(paging_options: %PagingOptions{page_size: 3}) end) == 0
        assert legacy_table_queries(fn -> Withdrawal.list(paging_options: %PagingOptions{page_size: 4}) end) == 1
      end

      test "an address sees the v1 withdrawals it sent or received once the transfers are backfilled, each once" do
        validate_legacy()
        address = address_hash()
        insert_legacy(:withdrawal, :eth, %{nonce: 100_003, transfer_from_address_hash: address})
        insert_legacy(:withdrawal, :mnt, %{nonce: 100_002, transfer_to_address_hash: address})

        insert_legacy(:withdrawal, :erc20, %{
          nonce: 100_001,
          transfer_from_address_hash: address,
          transfer_to_address_hash: address
        })

        insert_legacy(:withdrawal, :eth_mainnet, %{nonce: 100_000})

        # until then an address matches the L2 transaction sender, which v1 rows are not looked up by
        assert Withdrawal.list(address_hash: address) == []
        assert Withdrawal.count(address_hash: address) == 0

        BackgroundMigrations.set_optimism_withdrawal_transfers_finished(true)
        on_exit(fn -> BackgroundMigrations.set_optimism_withdrawal_transfers_finished(false) end)

        assert nonces(Withdrawal.list(address_hash: address)) == [100_003, 100_002, 100_001]
        assert Withdrawal.count(address_hash: address) == 3
      end

      test "the v1 total is the span of the nonces, which the validation found without a gap" do
        validate_legacy()
        insert_v2_withdrawal(1)
        for nonce <- 100_000..100_004, do: insert_legacy(:withdrawal, :eth, %{nonce: nonce})

        assert Withdrawal.count() == 6
        assert LegacyBridgeTransfer.count(:withdrawal, nil) == 5
      end

      test "a page of v1 withdrawals and their counts read indexes" do
        validate_legacy()
        insert_unrelated_legacy(1_000)
        address = address_hash()
        paging_options = %PagingOptions{page_size: 51, key: {500}}

        page_plan =
          QueryPlanHelper.plan("mantle_legacy_bridge_transfers", fn ->
            Withdrawal.list(paging_options: paging_options)
          end)

        assert page_plan =~ ~r/mantle_legacy_bridge_transfers_pkey[^\n]*\n\s*Index Cond: [^\n]*nonce < /

        count_plan = QueryPlanHelper.plan("mantle_legacy_bridge_transfers", fn -> Withdrawal.count() end)
        assert count_plan =~ "Index Only Scan Backward using mantle_legacy_bridge_transfers_pkey"
        refute count_plan =~ "Aggregate"

        BackgroundMigrations.set_optimism_withdrawal_transfers_finished(true)
        on_exit(fn -> BackgroundMigrations.set_optimism_withdrawal_transfers_finished(false) end)

        address_count_plan =
          QueryPlanHelper.plan("mantle_legacy_bridge_transfers", fn -> Withdrawal.count(address_hash: address) end)

        assert address_count_plan =~ "mantle_legacy_bridge_withdrawals_from_index"
        assert address_count_plan =~ "mantle_legacy_bridge_withdrawals_to_index"
        refute address_count_plan =~ "BitmapOr"
      end
    end

    defp validate_legacy, do: Constants.set_constant_value(LegacyBridgeTransfer.validated_constant(), "true")

    defp nonces(withdrawals), do: Enum.map(withdrawals, &Decimal.to_integer(&1.msg_nonce))

    # The number of queries `fun` sends to mantle_legacy_bridge_transfers
    defp legacy_table_queries(fun) do
      handler_id = {__MODULE__, make_ref()}
      test_process = self()

      :telemetry.attach(
        handler_id,
        [:explorer, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == test_process and String.contains?(metadata.query, ~s("mantle_legacy_bridge_transfers")),
            do: send(test_process, {handler_id, :query})
        end,
        nil
      )

      try do
        fun.()
      after
        :telemetry.detach(handler_id)
      end

      count_messages(handler_id, 0)
    end

    defp count_messages(handler_id, count) do
      receive do
        {^handler_id, :query} -> count_messages(handler_id, count + 1)
      after
        0 -> count
      end
    end

    defp insert_v2_withdrawal(nonce) do
      transaction = :transaction |> insert() |> with_block()

      Repo.insert!(%Withdrawal{
        msg_nonce: Decimal.new(Bitwise.bor(@v2_nonce, nonce)),
        hash: transaction_hash(),
        l2_transaction_hash: transaction.hash,
        l2_block_number: transaction.block_number
      })
    end

    defp insert_withdrawal_event(withdrawal_hash, event_type, seconds_ago) do
      Repo.insert!(%WithdrawalEvent{
        withdrawal_hash: withdrawal_hash,
        l1_event_type: event_type,
        l1_timestamp: DateTime.add(DateTime.utc_now(), seconds_ago, :second),
        l1_transaction_hash: transaction_hash(),
        l1_block_number: System.unique_integer([:positive])
      })
    end

    # The page keys the API hands out: the L1 block and the tie of a deposit, the nonce of a withdrawal
    defp deposit_pages(key, page_size) do
      page = Deposit.list(paging_options: %PagingOptions{page_size: page_size, key: key})
      ties = Enum.map(page, &deposit_tie/1)

      if length(page) == page_size,
        do: ties ++ deposit_pages({List.last(page).l1_block_number, List.last(ties)}, page_size),
        else: ties
    end

    defp deposit_tie(%{is_legacy: true, message_hash: message_hash}), do: message_hash
    defp deposit_tie(%{l2_transaction_hash: l2_transaction_hash}), do: l2_transaction_hash

    defp withdrawal_pages(key, page_size) do
      page_nonces = nonces(Withdrawal.list(paging_options: %PagingOptions{page_size: page_size, key: key}))

      if length(page_nonces) == page_size,
        do: page_nonces ++ withdrawal_pages({List.last(page_nonces)}, page_size),
        else: page_nonces
    end

    # Rows of other addresses, so that the planner weighs the indexes against a table that is not empty
    defp insert_unrelated_legacy(count) do
      now = DateTime.utc_now()

      Repo.insert_all(
        LegacyBridgeTransfer,
        for nonce <- 1..count, direction <- [:deposit, :withdrawal] do
          %{
            direction: direction,
            nonce: Decimal.new(nonce),
            transaction_hash: transaction_hash(),
            block_number: nonce,
            transfer_type: :eth,
            transfer_from_address_hash: address_hash(),
            transfer_to_address_hash: address_hash(),
            message_hash: transaction_hash(),
            migrated_withdrawal_hash: if(direction == :withdrawal, do: transaction_hash()),
            inserted_at: now,
            updated_at: now
          }
        end
      )
    end
  end
end
