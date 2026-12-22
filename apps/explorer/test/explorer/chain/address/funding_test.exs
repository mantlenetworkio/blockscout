# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Address.FundingTest do
  use Explorer.DataCase, async: false
  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  import Explorer.IndexedHistoryHelper

  alias Explorer.Chain.Address.Funding
  alias Explorer.Chain.Cache.Counters.BlocksCount
  alias Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsToAddressIdPartialIndex
  alias Explorer.QueryPlanHelper

  setup do
    set_history_indexed()

    %{address: insert(:address), funder: insert(:address)}
  end

  describe "first/2 with transactions" do
    test "returns the earliest successful transfer from someone else", %{address: address, funder: funder} do
      transfer(1, funder, address, value: 0)
      transfer(2, funder, address, status: :error)
      funding = transfer(3, funder, address, value: 7)
      transfer(4, insert(:address), address, value: 9)

      assert Funding.first(address.hash) == %{
               from_address_hash: funder.hash,
               transaction_hash: funding.hash,
               block_number: 3,
               timestamp: funding.block_timestamp,
               value: %Explorer.Chain.Wei{value: Decimal.new(7)}
             }
    end

    test "ignores pending and reorged transactions", %{address: address, funder: funder} do
      insert(:transaction, from_address: funder, to_address: address, value: 5)
      transfer(1, funder, address, block_consensus: false)

      assert Funding.first(address.hash) == nil
    end

    test "returns nil for an address that received nothing", %{address: address} do
      assert Funding.first(address.hash) == nil
    end
  end

  describe "first/2 with internal transactions" do
    test "returns an internal transfer that precedes the transactions", %{address: address, funder: funder} do
      call = transfer(1, insert(:address), insert(:contract_address), value: 0)
      internal_transfer(call, funder, address, value: 3)
      transfer(2, insert(:address), address, value: 9)

      assert %{from_address_hash: from, transaction_hash: hash, block_number: 1, value: value, timestamp: timestamp} =
               Funding.first(address.hash)

      assert {from, hash, timestamp} == {funder.hash, call.hash, call.block_timestamp}
      assert Decimal.equal?(value.value, 3)
    end

    test "reads the calls stored before their type became an enum", %{address: address, funder: funder} do
      call = transfer(1, insert(:address), insert(:contract_address), value: 0)
      internal_transfer(call, funder, address, call_type: :call, call_type_enum: nil)

      assert %{block_number: 1} = Funding.first(address.hash)
    end

    test "returns the transaction that precedes the internal transfer", %{address: address, funder: funder} do
      funding = transfer(1, funder, address, value: 9)
      call = transfer(2, insert(:address), insert(:contract_address), value: 0)
      internal_transfer(call, insert(:address), address, value: 3)

      assert %{transaction_hash: hash} = Funding.first(address.hash)
      assert hash == funding.hash
    end

    test "ignores the calls that moved no coins", %{address: address, funder: funder} do
      call = transfer(1, insert(:address), insert(:contract_address), value: 0)

      internal_transfer(call, funder, address, index: 1, value: 0)
      internal_transfer(call, funder, address, index: 2, error: "Parent reverted", gas_used: nil, output: nil)
      internal_transfer(call, funder, address, index: 3, call_type_enum: :delegatecall)
      internal_transfer(call, funder, address, index: 4, call_type: :delegatecall, call_type_enum: nil)
      internal_transfer(call, address, address, index: 5)

      assert Funding.first(address.hash) == nil
    end
  end

  describe "first/2 returns nil when the first transfer cannot be told" do
    test "the address sent a transaction before it", %{address: address, funder: funder} do
      transfer(1, address, funder, value: 0)
      transfer(2, funder, address, value: 9)

      assert Funding.first(address.hash) == nil
    end

    test "the address sent a transaction earlier in the same block", %{address: address, funder: funder} do
      sent = transfer(1, address, funder, value: 0)
      :transaction |> insert(from_address: funder, to_address: address, value: 9) |> with_block(sent.block, status: :ok)

      assert Funding.first(address.hash) == nil
    end

    test "the address got its coins from its own deposit transaction", %{address: address, funder: funder} do
      transfer(1, address, address, type: 126, value: 5)
      transfer(2, funder, address, value: 9)

      assert Funding.first(address.hash) == nil
    end

    test "it is a selfdestruct, which may have been reverted", %{address: address, funder: funder} do
      call = transfer(1, insert(:address), insert(:contract_address), value: 0)
      internal_transfer(call, funder, address, type: :selfdestruct)
      transfer(2, funder, address, value: 9)

      assert Funding.first(address.hash) == nil
    end

    test "the internal transactions are not looked up by address id yet", %{address: address, funder: funder} do
      transfer(1, funder, address, value: 9)
      set_internal_transactions_address_ids_ready(false)

      assert Funding.first(address.hash) == nil
    end

    test "many blocks wait for their internal transactions", %{address: address, funder: funder} do
      transfer(1, funder, address, value: 9)

      set_pending_blocks_count(100)
      assert %{block_number: 1} = Funding.first(address.hash)

      set_pending_blocks_count(101)
      assert Funding.first(address.hash) == nil
    end

    test "many blocks are missing", %{address: address, funder: funder} do
      transfer(10, funder, address, value: 9)
      BlocksCount.set_count(5)

      assert Funding.first(address.hash) == nil
    end

    test "a block before it is missing", %{address: address, funder: funder} do
      transfer(10, funder, address, value: 9)

      insert(:missing_block_range, from_number: 20, to_number: 11)
      assert %{block_number: 10} = Funding.first(address.hash)

      insert(:missing_block_range, from_number: 9, to_number: 9)
      assert Funding.first(address.hash) == nil
    end

    test "it is an internal transfer of a failed transaction", %{address: address, funder: funder} do
      call = transfer(1, insert(:address), insert(:contract_address), value: 0, status: :error)
      internal_transfer(call, funder, address, value: 3)
      transfer(2, funder, address, value: 9)

      assert Funding.first(address.hash) == nil
    end

    test "too many transactions without coins precede it", %{address: address, funder: funder} do
      block = insert(:block, number: 1)
      for _ <- 1..49, do: transfer(block, funder, address, value: 0)
      other_address = insert(:address)
      for _ <- 1..50, do: transfer(block, funder, other_address, value: 0)

      transfer(2, funder, address, value: 9)
      transfer(3, funder, other_address, value: 9)

      assert %{block_number: 2} = Funding.first(address.hash)
      assert Funding.first(other_address.hash) == nil
    end

    test "too many internal transactions without coins precede a transaction", %{address: address, funder: funder} do
      call = transfer(1, insert(:address), insert(:contract_address), value: 0)
      for index <- 1..51, do: internal_transfer(call, funder, address, index: index, value: 0)
      transfer(2, funder, address, value: 9)

      assert Funding.first(address.hash) == nil
    end

    if @chain_type == :optimism do
      test "a Mantle v1 deposit of MNT arrived before it", %{address: address, funder: funder} do
        transfer(10, funder, address, value: 9)

        insert_legacy_deposit(:eth, address, 5)
        # it was sent from L1 before the transfer, but arrived after it
        insert_legacy_deposit(:mnt, address, 11)
        assert %{block_number: 10} = Funding.first(address.hash)

        insert_legacy_deposit(:mnt, address, 10)
        assert Funding.first(address.hash) == nil
      end

      test "a Mantle v1 deposit of MNT failed before it and was replayed", %{address: address, funder: funder} do
        transfer(10, funder, address, value: 9)
        message_hash = insert_legacy_deposit(:mnt, address, 11)

        insert(:op_message_relay,
          message_hash: message_hash,
          event_type: :FailedRelayedMessage,
          chain: :l2,
          block_number: 9
        )

        assert %{block_number: 10} = Funding.first(address.hash)

        insert_legacy_deposit(:mnt, address, 9)
        assert Funding.first(address.hash) == nil
      end

      test "it is not known when a Mantle v1 deposit of MNT arrived", %{address: address, funder: funder} do
        transfer(10, funder, address, value: 9)
        insert_legacy_deposit(:mnt, address, nil)

        assert Funding.first(address.hash) == nil
      end

      test "too many Mantle v1 deposits were received to check them all", %{address: address, funder: funder} do
        transfer(10, funder, address, value: 9)
        for _ <- 1..49, do: insert_legacy_deposit(:eth, address, 5)
        assert %{block_number: 10} = Funding.first(address.hash)

        insert_legacy_deposit(:eth, address, 5)
        assert Funding.first(address.hash) == nil
      end

      defp insert_legacy_deposit(type, recipient, relay_block_number) do
        message_hash = block_hash()

        Explorer.OptimismLegacyBridgeFixtures.insert_legacy(:deposit, type, %{
          nonce: System.unique_integer([:positive]),
          message_hash: to_string(message_hash),
          transfer_to_address_hash: recipient.hash,
          timestamp: ~U[2023-07-01 00:00:00.000000Z]
        })

        if relay_block_number do
          insert(:op_message_relay, message_hash: message_hash, chain: :l2, block_number: relay_block_number)
        end

        message_hash
      end
    end
  end

  test "reads each source through the index of the address, in order and up to a limit", %{
    address: address,
    funder: funder
  } do
    CreateInternalTransactionsToAddressIdPartialIndex.db_index_operation()

    for number <- 1..30 do
      call = transfer(number, insert(:address), insert(:contract_address), value: 0)
      internal_transfer(call, funder, insert(:address), value: 1)
    end

    call = transfer(31, insert(:address), insert(:contract_address), value: 0)
    internal_transfer(call, funder, address, value: 0)
    transfer(32, funder, address, value: 9)
    transfer(33, address, funder, value: 1)

    # sorting a few rows is as cheap as reading them in order, so the planner may do either in a test
    Repo.query!("SET LOCAL enable_bitmapscan = off")
    Repo.query!("SET LOCAL enable_sort = off")

    # a source without a transfer is asked for a second time, whether the limit cut it
    [internal_plan, internal_limit_plan] = plans_by("internal_transactions", "to_address_id = ", address)
    [sent_plan] = plans_by("transactions", "from_address_hash = ", address)
    [direct_plan] = plans_by("transactions", "to_address_hash = ", address)

    # in production only the ascending of the two indexes is left
    assert sent_plan =~ ~r/Limit[^\n]*\n\s*->\s+Index [^\n]* transactions_from_address_hash_with_pending_index/

    assert direct_plan =~
             ~r/Limit[^\n]*\n\s*->\s+Index Scan [^\n]*transactions_to_address_hash_with_pending_index[^\n]*\n\s*Index Cond: [^\n]*to_address_hash = [^\n]*block_number <= /

    assert internal_plan =~
             ~r/Limit[^\n]*\n\s*->\s+Index Scan Backward using internal_transactions_to_address_id_partial_index[^\n]*\n\s*Index Cond: [^\n]*to_address_id = [^\n]*block_number <= /

    assert internal_limit_plan =~ "Index Scan Backward using internal_transactions_to_address_id_partial_index"

    for plan <- [sent_plan, direct_plan, internal_plan, internal_limit_plan], do: refute(plan =~ "Sort")
  end

  defp plans_by(table, condition, address) do
    table
    |> QueryPlanHelper.plans(fn -> Funding.first(address.hash) end)
    |> Enum.filter(&(&1 =~ "Index Cond: ((#{condition}"))
  end

  defp transfer(block_or_number, from_address, to_address, attrs) do
    block = if is_integer(block_or_number), do: insert(:block, number: block_or_number), else: block_or_number
    {collated_attrs, attrs} = Keyword.split(attrs, [:status, :block_consensus])

    :transaction
    |> insert(Keyword.merge([from_address: from_address, to_address: to_address, value: 1], attrs))
    |> with_block(block, Keyword.merge([status: :ok], collated_attrs))
    |> Map.put(:block, block)
  end

  defp internal_transfer(transaction, from_address, to_address, attrs) do
    type = Keyword.get(attrs, :type, :call)
    factory = if type == :selfdestruct, do: :internal_transaction_selfdestruct, else: :internal_transaction
    call_type = if type == :call, do: [call_type: nil, call_type_enum: :call], else: []

    insert(
      factory,
      [
        from_address: from_address,
        to_address: to_address,
        transaction_index: transaction.index,
        block_number: transaction.block_number,
        index: 1,
        value: 1
      ]
      |> Keyword.merge(call_type)
      |> Keyword.merge(attrs)
    )
  end
end
