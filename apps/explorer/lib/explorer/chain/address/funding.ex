# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Address.Funding do
  @moduledoc """
    Finds what first funded an externally owned account: the earliest transfer of the native coin it received, either
    from a transaction or from an internal transaction (a bridge, a multisig, a distribution contract).

    Nothing is stored for it. Each source is read through its per-address index from the oldest entry, stops at the
    first transfer, and never reads more than `@max_scanned_rows` rows, so an address with millions of incoming
    transactions costs as little as any other.

    A wrong origin of funds is worse than none, so the result is `nil` whenever the first transfer cannot be told:

    - blocks or internal transactions are still being indexed, and an earlier transfer may be among the missing ones;
    - the address sent a transaction before the earliest transfer found. It paid for the gas, so it was funded before by
      something that leaves no transfer: a genesis allocation, or the coins a deposit transaction mints to its sender;
    - the address received a Mantle v1 deposit before that transfer. Such a deposit mints the coins without a trace;
    - the transfer is a selfdestruct, which is stored without the error of the call it may have been reverted with;
    - the scan reached its limit.

    Internal transactions of blocks that the indexer is configured not to trace cannot be told from ones that never
    happened, so on such a network a transfer among them is overlooked.
  """

  use Utils.RuntimeEnvHelper, chain_type: [:explorer, :chain_type]

  import Ecto.Query
  import Explorer.Chain, only: [select_repo: 1]

  alias Explorer.Chain
  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Chain.Cache.Counters.{PendingBlockOperationCount, PendingTransactionOperationCount}
  alias Explorer.Chain.{Hash, InternalTransaction, PendingOperationsHelper, Transaction, Wei}
  alias Explorer.Chain.Optimism.LegacyBridgeTransfer
  alias Explorer.Utility.{AddressIdToAddressHash, MissingBlockRange}

  # Rows that carry no coins are rare before the first transfer, while each one read may cost a random disk read
  @max_scanned_rows 50

  # The newest blocks are always waiting for their internal transactions, and a node may fail to trace an odd old one
  @max_pending_blocks 100

  @type t :: %{
          from_address_hash: Hash.Address.t(),
          transaction_hash: Hash.Full.t(),
          block_number: non_neg_integer(),
          timestamp: DateTime.t(),
          value: Wei.t()
        }

  @doc """
    Returns the transfer that first funded an address, or `nil` if there is none or it cannot be told.

    ## Parameters
    - `address_hash`: The externally owned account. A contract may be funded by its own creation, which is not looked at.
    - `options`: `[api?: true]` to read from the replica.
  """
  @spec first(Hash.Address.t(), [Chain.api?()]) :: t() | nil
  def first(address_hash, options \\ []) do
    if history_indexed?() do
      first_sent = first_sent_position(address_hash, options)

      with internal when internal != :unknown <- first_internal(address_hash, first_sent, options),
           direct when direct != :unknown <- first_direct(address_hash, internal || first_sent, options),
           %{} = transfer <- earliest(direct, internal),
           true <- is_nil(first_sent) or position(transfer) < position(first_sent),
           %{} = funding <- to_funding(transfer, options),
           nil <- MissingBlockRange.intersects_with_range(0, funding.block_number, options),
           false <- legacy_deposit_arrived_by?(address_hash, funding.block_number, options) do
        funding
      else
        _ -> nil
      end
    end
  end

  # Everything here is cached. The ratio tells an initial indexing, while the few blocks missing later on are looked up
  # once the transfer is found. The same lookup for pending blocks would be slow: their table is a queue, and while a
  # backfill drains it, a query has to step over all the rows deleted since the last vacuum.
  defp history_indexed? do
    address_ids_filled?() and pending_blocks_count() <= @max_pending_blocks and
      Chain.finished_indexing_from_ratio?(Chain.indexed_ratio_blocks())
  end

  # The internal transactions are looked up by address id only, as the fallback to hashes cannot use a single index
  defp address_ids_filled? do
    BackgroundMigrations.get_heavy_indexes_create_address_ids_internal_transactions_indexes_finished() == true and
      BackgroundMigrations.get_fill_internal_transactions_address_ids_finished() == true
  end

  defp pending_blocks_count do
    case PendingOperationsHelper.pending_operations_type() do
      "blocks" -> PendingBlockOperationCount.get()
      "transactions" -> PendingTransactionOperationCount.get()
    end
  end

  # Deposit transactions count as sent, although their gas is paid on L1: they mint coins to their sender
  defp first_sent_position(address_hash, options) do
    Transaction
    |> where([t], t.from_address_hash == ^address_hash and not is_nil(t.block_number))
    |> order_by([t], asc: t.block_number, asc: t.index, asc: t.inserted_at, desc: t.hash)
    |> limit(1)
    |> select([t], %{block_number: t.block_number, transaction_index: t.index})
    |> select_repo(options).one()
  end

  defp first_direct(address_hash, up_to, options) do
    Transaction
    |> where([t], t.to_address_hash == ^address_hash and not is_nil(t.block_number))
    |> where_up_to_block(up_to)
    |> order_by([t], asc: t.block_number, asc: t.index, asc: t.inserted_at, desc: t.hash)
    |> select([t], %{
      block_number: t.block_number,
      transaction_index: t.index,
      transaction_hash: t.hash,
      timestamp: t.block_timestamp,
      status: t.status,
      block_consensus: t.block_consensus,
      from_address_hash: t.from_address_hash,
      value: t.value
    })
    |> first_match(
      dynamic(
        [t],
        t.value > ^0 and t.status == ^:ok and t.block_consensus == true and t.from_address_hash != ^address_hash
      ),
      options
    )
  end

  defp first_internal(address_hash, up_to, options) do
    case AddressIdToAddressHash.hash_to_id(address_hash, options) do
      nil ->
        nil

      address_id ->
        InternalTransaction
        |> where([it], it.to_address_id == ^address_id)
        |> InternalTransaction.where_is_different_from_parent_transaction()
        |> where_up_to_block(up_to)
        |> order_by([it], asc: it.block_number, asc: it.transaction_index, asc: it.index)
        |> select([it], %{
          block_number: it.block_number,
          transaction_index: it.transaction_index,
          type: it.type,
          call_type: it.call_type,
          call_type_enum: it.call_type_enum,
          error_id: it.error_id,
          from_address_id: it.from_address_id,
          value: it.value
        })
        |> first_match(
          # A delegatecall reports the value of its parent and moves nothing
          dynamic(
            [it],
            it.value > ^0 and is_nil(it.error_id) and it.from_address_id != ^address_id and
              (it.type == ^:selfdestruct or it.call_type_enum == ^:call or it.call_type == ^:call)
          ),
          options
        )
    end
  end

  defp where_up_to_block(query, nil), do: query
  defp where_up_to_block(query, %{block_number: block_number}), do: where(query, [t], t.block_number <= ^block_number)

  # The limit is inside, so that it bounds the rows read, and not the rows found
  defp first_match(ordered_query, filter, options) do
    ordered_query
    |> limit(@max_scanned_rows)
    |> subquery()
    |> where(^filter)
    |> order_by([t], asc: t.block_number, asc: t.transaction_index)
    |> limit(1)
    |> select_repo(options).one()
    |> case do
      nil -> if more_rows?(ordered_query, options), do: :unknown
      match -> match
    end
  end

  defp more_rows?(ordered_query, options) do
    ordered_query
    |> offset(@max_scanned_rows)
    |> limit(1)
    |> select_repo(options).one()
    |> is_nil()
    |> Kernel.not()
  end

  defp earliest(direct, internal) do
    [direct, internal]
    |> Enum.reject(&is_nil/1)
    |> Enum.min_by(&position/1, fn -> nil end)
  end

  defp position(%{block_number: block_number, transaction_index: index}), do: {block_number, index}

  defp to_funding(%{transaction_hash: _} = direct, _options) do
    Map.take(direct, [:from_address_hash, :transaction_hash, :block_number, :timestamp, :value])
  end

  defp to_funding(%{type: :selfdestruct}, _options), do: nil

  defp to_funding(%{block_number: block_number, transaction_index: index} = internal, options) do
    # The status is checked, because old traces may lack the error of a call that was reverted with its transaction
    transaction =
      Transaction
      |> where([t], t.block_number == ^block_number and t.index == ^index)
      |> where([t], t.block_consensus == true and t.status == ^:ok)
      |> select([t], %{transaction_hash: t.hash, timestamp: t.block_timestamp})
      |> select_repo(options).one()

    from_address_hash = AddressIdToAddressHash.id_to_hash(internal.from_address_id, options)

    if transaction && from_address_hash do
      Map.merge(transaction, %{
        from_address_hash: from_address_hash,
        block_number: block_number,
        value: internal.value
      })
    end
  end

  defp legacy_deposit_arrived_by?(address_hash, block_number, options) do
    chain_type() == :optimism and LegacyBridgeTransfer.mnt_deposit_arrived_by?(address_hash, block_number, options)
  end
end
