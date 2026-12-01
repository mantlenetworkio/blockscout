# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Optimism.Deposit do
  @moduledoc "Models a deposit for Optimism."

  use Explorer.Schema

  import Explorer.Chain, only: [default_paging_options: 0, select_repo: 1]

  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Chain.{Data, Hash, Transaction}
  alias Explorer.Chain.Optimism.{LegacyBridgeTransfer, MessageRelay}
  alias Explorer.PagingOptions

  @required_attrs ~w(l1_block_number l1_transaction_hash l1_transaction_origin l2_transaction_hash)a
  @optional_attrs ~w(l1_block_timestamp message_hash transfer_type transfer_from_address_hash transfer_to_address_hash
                     l1_token_address_hash l2_token_address_hash transfer_amount mnt_value eth_value)a
  @allowed_attrs @required_attrs ++ @optional_attrs

  @typedoc """
    * `l1_block_number` - The block number on L1 when the L1 transaction occurred.
    * `l1_block_timestamp` - Timestamp of the L1 block.
    * `l1_transaction_hash` - The deposit transaction hash on L1.
    * `l1_transaction_origin` - Origin address of the deposit.
    * `l2_transaction_hash` - The corresponding L2 transaction hash of the deposit.
    * `l2_transaction` - An instance of `Explorer.Chain.Transaction` referenced by `l2_transaction_hash`.
    * `message_hash` - The versioned hash of the cross-domain message, `nil` when the deposit is not a messenger message.
    * `transfer_type` - `eth`, `mnt` or `erc20` for an authenticated bridge transfer, `message` for anything else.
    * `transfer_from_address_hash` / `transfer_to_address_hash` - The bridge sender and recipient. For a `message`: the
      messenger-level sender and target, or the deposit's `from` and `to` when it is not a messenger message.
    * `l1_token_address_hash` / `l2_token_address_hash` - The token on each chain (`erc20` only).
    * `transfer_amount` - The bridged amount, `nil` for a `message`.
    * `mnt_value` / `eth_value` - The MNT and ETH values delivered with the message.
  """
  @primary_key false
  typed_schema "op_deposits" do
    field(:l1_block_number, :integer)
    field(:l1_block_timestamp, :utc_datetime_usec)
    field(:l1_transaction_hash, Hash.Full)
    field(:l1_transaction_origin, Hash.Address)
    field(:message_hash, Hash.Full)
    field(:transfer_type, Ecto.Enum, values: [:eth, :mnt, :erc20, :message])
    field(:transfer_from_address_hash, Hash.Address)
    field(:transfer_to_address_hash, Hash.Address)
    field(:l1_token_address_hash, Hash.Address)
    field(:l2_token_address_hash, Hash.Address)
    field(:transfer_amount, :decimal)
    field(:mnt_value, :decimal)
    field(:eth_value, :decimal)

    belongs_to(:l2_transaction, Transaction,
      foreign_key: :l2_transaction_hash,
      primary_key: true,
      references: :hash,
      type: Hash.Full
    )

    timestamps()
  end

  def changeset(%__MODULE__{} = deposit, attrs \\ %{}) do
    deposit
    |> cast(attrs, @allowed_attrs)
    |> validate_required(@required_attrs)
    |> foreign_key_constraint(:l2_transaction_hash)
  end

  def last_deposit_l1_block_number_query do
    from(d in __MODULE__,
      select: {d.l1_block_number, d.l1_transaction_hash},
      order_by: [desc: d.l1_block_number],
      limit: 1
    )
  end

  @doc """
    Forms a query to remove all Deposits with the specified L1 block number.
    Used by the `Indexer.Fetcher.Optimism.Deposit` module.

    ## Parameters
    - `l1_block_number`: The L1 block number for which the Deposits should be removed
                         from the `op_deposits` database table.

    ## Returns
    - A query which can be used by the `delete_all` function.
  """
  @spec remove_deposits_query(non_neg_integer()) :: Ecto.Queryable.t()
  def remove_deposits_query(l1_block_number) do
    from(d in __MODULE__, where: d.l1_block_number == ^l1_block_number)
  end

  @doc """
  Lists `t:Explorer.Chain.Optimism.Deposit.t/0`'s' in descending order based on l1_block_number and l2_transaction_hash.

  Accepts an optional `:address_hash` filter (`Hash.Address.t()` or `nil`). Once the bridge transfers are backfilled
  (`Explorer.Migrator.OptimismDepositTransfers`) it matches the deposits the address sent or received through the
  bridge; until then, the deposits whose L1 origin it is.

  Each item also carries the L2 relay result of its message (`message_hash`, `relay_status`, `relay_transaction_hash`)
  and what a replay needs (`msg_data`, `msg_target_address_hash`), all read with one query per page.

  On Mantle mainnet and Sepolia the list goes on with the v1 (pre-Bedrock) deposits
  (`Explorer.Chain.Optimism.LegacyBridgeTransfer`, `is_legacy: true`) once their backfill is validated, unless
  `legacy?: false` is given or the address filter is still the L1 origin, which v1 rows do not store. They take the
  same order, the v0 message hash in place of the L2 transaction hash, and sit in L1 blocks older than any v2 deposit.
  A v1 deposit has no L1 origin; its L2 transaction is the one that relayed it, so it has none (and no gas limit)
  until it is relayed; and the v2 messenger cannot replay it.
  """
  @spec list :: [__MODULE__.t()]
  def list(options \\ []) do
    paging_options = Keyword.get(options, :paging_options, default_paging_options())
    address_filter = options |> Keyword.get(:address_hash) |> address_filter()

    case paging_options do
      %PagingOptions{key: {0, _l2_transaction_hash}} ->
        []

      _ ->
        base_query =
          from(
            d in deposits(address_filter, paging_options),
            inner_join: t in Transaction,
            on: t.hash == d.l2_transaction_hash and t.status == :ok,
            select: %{
              l1_block_number: d.l1_block_number,
              l1_block_timestamp: d.l1_block_timestamp,
              l1_transaction_hash: d.l1_transaction_hash,
              l1_transaction_origin: d.l1_transaction_origin,
              l2_transaction_hash: d.l2_transaction_hash,
              l2_transaction_gas_limit: t.gas,
              l2_transaction_to_address_hash: t.to_address_hash,
              l2_transaction_input: t.input,
              is_legacy: false
            },
            order_by: [desc: d.l1_block_number, desc: d.l2_transaction_hash]
          )

        repo = select_repo(options)

        deposits =
          base_query
          |> filter_by_origin(address_filter)
          |> page_deposits(paging_options)
          |> limit(^paging_options.page_size)
          |> repo.all(timeout: :infinity)

        legacy_deposits =
          if page_above_legacy_range?(deposits, paging_options.page_size),
            do: [],
            else: legacy_deposits(address_filter, paging_options, options)

        (deposits ++ legacy_deposits)
        |> Enum.sort_by(&{&1.l1_block_number, tie(&1).bytes}, :desc)
        |> Enum.take(paging_options.page_size)
        |> with_relays(repo)
    end
  end

  # Every v1 deposit sits at or below the last L1 block of the legacy range, so a full page of v2 deposits above that
  # block leaves no room for one. Without the range configured, the v1 deposits are read and merged.
  defp page_above_legacy_range?(deposits, page_size) do
    l1_end_block = Application.get_env(:indexer, Indexer.Fetcher.Optimism.LegacyBridge, [])[:l1_end_block]

    length(deposits) == page_size and is_integer(l1_end_block) and List.last(deposits).l1_block_number > l1_end_block
  end

  # The v1 deposits after the page key, at most a page of them. The page is cut after merging them with the v2 ones.
  defp legacy_deposits({:origin, _address_hash}, _paging_options, _options), do: []

  defp legacy_deposits(address_filter, %PagingOptions{key: key, page_size: page_size}, options) do
    if Keyword.get(options, :legacy?, true) and LegacyBridgeTransfer.served?(options) do
      address_filter
      |> filter_address()
      |> LegacyBridgeTransfer.deposits_page_query(key, page_size)
      |> select_repo(options).all(timeout: :infinity)
      |> Enum.map(fn row ->
        %{
          l1_block_number: row.block_number,
          l1_block_timestamp: row.timestamp,
          l1_transaction_hash: row.transaction_hash,
          l1_transaction_origin: nil,
          l2_transaction_hash: nil,
          l2_transaction_gas_limit: nil,
          message_hash: row.message_hash,
          is_legacy: true
        }
      end)
    else
      []
    end
  end

  defp filter_address({:transfer, address_hash}), do: address_hash
  defp filter_address(nil), do: nil

  # What a deposit is ordered and paged by after its L1 block: its L2 transaction hash, or the v0 message hash of a v1
  # deposit
  defp tie(%{is_legacy: true, message_hash: message_hash}), do: message_hash
  defp tie(%{l2_transaction_hash: l2_transaction_hash}), do: l2_transaction_hash

  @doc """
    Returns the number of deposits. Unlike `list/1`, it includes the deposits whose L2 transaction failed or is not
    indexed yet: leaving them out would take a lookup in `transactions` for each deposit. It includes the v1 deposits
    `list/1` serves, pending ones too.

    ## Parameters
    - `options`: A keyword list of options:
      - `:api?` - Whether the function is being called from an API context.
      - `:address_hash` - An optional `Hash.Address.t()` to restrict the count to the address's deposits, as
        `list/1` matches them.

    ## Returns
    - A total number of deposits.
  """
  @spec count(list()) :: non_neg_integer()
  def count(options \\ []) do
    address_filter = options |> Keyword.get(:address_hash) |> address_filter()

    v2_count =
      address_filter
      |> count_query()
      |> select_repo(options).one()

    v2_count + legacy_count(address_filter, options)
  end

  defp legacy_count({:origin, _address_hash}, _options), do: 0

  defp legacy_count(address_filter, options),
    do: LegacyBridgeTransfer.count(:deposit, filter_address(address_filter), options)

  # The count reads `op_deposits` alone. Probing `transactions` for each deposit, to leave out the ones `list/1` does
  # not show, took 7.8 s for 1,030 deposits with a cold cache. An address's deposits are counted from the two transfer
  # address indexes once the transfers are backfilled, and from the origin index until then.
  #
  # Each side is counted from its index alone, which holds the deposit's L2 transaction hash, and UNION drops the second
  # copy of a deposit to oneself. A count of `from = a OR to = a` reads a table page for each deposit of the address.
  defp count_query({:transfer, address_hash}) do
    [sent, received] =
      for column <- [:transfer_from_address_hash, :transfer_to_address_hash],
          do: from(d in __MODULE__, where: field(d, ^column) == ^address_hash, select: %{hash: d.l2_transaction_hash})

    from(d in subquery(union(sent, ^received)), select: count())
  end

  defp count_query(address_filter), do: from(d in filter_by_origin(__MODULE__, address_filter), select: count())

  # An address matches the deposits it sent or received through the bridge once their transfers are backfilled, and the
  # deposits it originated on L1 until then. Read once per call, so that a call never mixes the two.
  defp address_filter(nil), do: nil

  defp address_filter(address_hash) do
    if BackgroundMigrations.get_optimism_deposit_transfers_finished(),
      do: {:transfer, address_hash},
      else: {:origin, address_hash}
  end

  # A page of each side of the address, so that a heavy address reads at most two pages, each an ordered index range
  defp deposits({:transfer, address_hash}, paging_options) do
    sent = address_page(:transfer_from_address_hash, address_hash, paging_options)
    received = address_page(:transfer_to_address_hash, address_hash, paging_options)

    subquery(union(from(d in subquery(sent)), ^from(d in subquery(received))))
  end

  defp deposits(_address_filter, _paging_options), do: __MODULE__

  defp address_page(column, address_hash, paging_options) do
    from(d in __MODULE__,
      inner_join: t in Transaction,
      on: t.hash == d.l2_transaction_hash and t.status == :ok,
      where: field(d, ^column) == ^address_hash,
      order_by: [desc: d.l1_block_number, desc: d.l2_transaction_hash],
      limit: ^paging_options.page_size
    )
    |> page_deposits(paging_options)
  end

  defp filter_by_origin(query, {:origin, address_hash}) do
    from(d in query, where: d.l1_transaction_origin == ^address_hash)
  end

  defp filter_by_origin(query, _address_filter), do: query

  # Adds the L2 relay result of each deposit (one query for the page, from `repo`, the one the deposits were read from)
  # and, for deposits relayed by the L2CrossDomainMessenger, the replay transaction data: the L2 transaction input and
  # its target. A v1 deposit gets the transaction that relayed it as its L2 transaction, with its gas limit (one more
  # query, only for a page with relayed v1 deposits).
  @spec with_relays([map()], module()) :: [map()]
  defp with_relays(deposits, repo) do
    messenger = MessageRelay.l2_cross_domain_messenger()
    message_hashes = Enum.map(deposits, &relay_message_hash(&1, messenger))

    summaries =
      message_hashes
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> MessageRelay.summaries(:l2, repo: repo)

    relay_gas_limits = legacy_relay_gas_limits(deposits, summaries, repo)

    deposits
    |> Enum.zip(message_hashes)
    |> Enum.map(fn {deposit, message_hash} ->
      summary = Map.get(summaries, message_hash, %{})

      {msg_data, msg_target_address_hash} =
        if is_nil(message_hash) or deposit.is_legacy,
          do: {nil, nil},
          else: {deposit.l2_transaction_input, deposit.l2_transaction_to_address_hash}

      deposit
      |> Map.drop([:l2_transaction_input, :l2_transaction_to_address_hash])
      |> Map.merge(%{
        message_hash: message_hash,
        relay_status: summary[:status],
        relay_transaction_hash: summary[:transaction_hash],
        msg_data: msg_data,
        msg_target_address_hash: msg_target_address_hash
      })
      |> with_legacy_relay_transaction(summary[:transaction_hash], relay_gas_limits)
    end)
  end

  defp legacy_relay_gas_limits(deposits, summaries, repo) do
    deposits
    |> Enum.flat_map(fn
      %{is_legacy: true, message_hash: message_hash} ->
        List.wrap(summaries[message_hash][:transaction_hash])

      _deposit ->
        []
    end)
    |> case do
      [] ->
        %{}

      transaction_hashes ->
        from(t in Transaction, where: t.hash in ^transaction_hashes, select: {t.hash, t.gas})
        |> repo.all(timeout: :infinity)
        |> Map.new()
    end
  end

  defp with_legacy_relay_transaction(%{is_legacy: true} = deposit, relay_transaction_hash, gas_limits),
    do: %{
      deposit
      | l2_transaction_hash: relay_transaction_hash,
        l2_transaction_gas_limit: Map.get(gas_limits, relay_transaction_hash)
    }

  defp with_legacy_relay_transaction(deposit, _relay_transaction_hash, _gas_limits), do: deposit

  # A v1 deposit was relayed by the legacy L2 messenger under its v0 hash.
  defp relay_message_hash(%{is_legacy: true, message_hash: message_hash}, _messenger), do: message_hash

  # The L2 transaction of a deposit relayed by the L2CrossDomainMessenger calls its relayMessage, so the input is the
  # calldata whose keccak256 the messenger emits.
  defp relay_message_hash(
         %{
           l2_transaction_to_address_hash: %Hash{} = to_address_hash,
           l2_transaction_input: %Data{bytes: input}
         },
         messenger
       ) do
    if Hash.to_string(to_address_hash) == messenger do
      MessageRelay.message_hash(input)
    end
  end

  defp relay_message_hash(_deposit, _messenger), do: nil

  defp page_deposits(query, %PagingOptions{key: nil}), do: query

  # A row comparison keeps the filters added before it (`or_where` would OR with them) and lets Postgres start the
  # index scan right at the page key.
  defp page_deposits(query, %PagingOptions{key: {block_number, l2_transaction_hash}}) do
    from(d in query,
      where:
        fragment(
          "(?, ?) < (?, ?)",
          d.l1_block_number,
          d.l2_transaction_hash,
          type(^block_number, :integer),
          type(^l2_transaction_hash, Hash.Full)
        )
    )
  end
end
