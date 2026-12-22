defmodule Explorer.Chain.Optimism.LegacyBridgeTransfer do
  @moduledoc """
    Models a Mantle v1 (pre-Bedrock) bridge message: a deposit or withdrawal of the legacy cross-domain messengers,
    rebuilt from chain data by `Indexer.Fetcher.Optimism.LegacyBridge` and decoded by
    `Explorer.Chain.Optimism.LegacyBridgeMessage`.

    The rows live apart from `op_deposits` / `op_withdrawals`, so that the upstream fetchers never see them. Once they
    are validated, the bridge history (`Explorer.Chain.Optimism.BridgeHistory`) and the explorer's deposit and
    withdrawal lists (`Explorer.Chain.Optimism.Deposit`, `Explorer.Chain.Optimism.Withdrawal`) serve them.
  """

  use Explorer.Schema

  import Explorer.Chain, only: [select_repo: 1]

  alias Explorer.Application.Constants
  alias Explorer.Chain.{Data, Hash}
  alias Explorer.Chain.Optimism.MessageRelay
  alias Explorer.Repo

  @typedoc """
    * `direction` - `deposit` (L1 to L2) or `withdrawal` (L2 to L1).
    * `nonce` - The legacy messenger nonce (version 0).
    * `transaction_hash`, `block_number`, `timestamp` - The initiating transaction: on L1 for a deposit, on L2 for a
      withdrawal.
    * `transfer_type`, `transfer_from_address_hash`, `transfer_to_address_hash`, `l1_token_address_hash`,
      `l2_token_address_hash`, `transfer_amount` - The bridge transfer, as for `op_deposits` / `op_withdrawals`.
    * `message_hash` - The v0 message hash the legacy messengers emit in their relay events.
    * `migrated_withdrawal_hash`, `migrated_message_hash`, `migrated_msg_data`, `migrated_gas_limit` - A withdrawal's
      identity after the Bedrock migration: the hash the v2 portal proves and finalizes, the hash the v2 messenger
      relays under, and the message a replay sends.
  """
  @primary_key false
  typed_schema "mantle_legacy_bridge_transfers" do
    field(:direction, Ecto.Enum, values: [:deposit, :withdrawal], primary_key: true)
    field(:nonce, :decimal, primary_key: true)
    field(:transaction_hash, Hash.Full)
    field(:block_number, :integer)
    field(:timestamp, :utc_datetime_usec)
    field(:transfer_type, Ecto.Enum, values: [:eth, :mnt, :erc20, :message])
    field(:transfer_from_address_hash, Hash.Address)
    field(:transfer_to_address_hash, Hash.Address)
    field(:l1_token_address_hash, Hash.Address)
    field(:l2_token_address_hash, Hash.Address)
    field(:transfer_amount, :decimal)
    field(:message_hash, Hash.Full)
    field(:migrated_withdrawal_hash, Hash.Full)
    field(:migrated_message_hash, Hash.Full)
    field(:migrated_msg_data, Data)
    field(:migrated_gas_limit, :decimal)

    timestamps()
  end

  @validated_constant "optimism_legacy_bridge_validated"
  @max_checked_deposits 50

  @fields ~w(direction nonce transaction_hash block_number timestamp transfer_type transfer_from_address_hash
              transfer_to_address_hash l1_token_address_hash l2_token_address_hash transfer_amount message_hash
              migrated_withdrawal_hash migrated_message_hash migrated_msg_data migrated_gas_limit)a

  @doc """
    Returns the name of the constant that tells whether the backfilled rows are validated against the chain (`"true"`)
    or failed it (`"false"`). Only validated rows are served.
  """
  @spec validated_constant() :: String.t()
  def validated_constant, do: @validated_constant

  @doc """
    Tells whether the v1 history is served: only once its backfill is validated against the chain.

    ## Parameters
    - `options`: `[api?: true]` to read from the replica.
  """
  @spec served?(keyword()) :: boolean()
  def served?(options \\ []), do: Constants.get_constant_value(@validated_constant, options) == "true"

  @doc """
    Forms the query of a page of v1 deposits, newest first: `(block_number, message_hash)` descending, the v0 message
    hash breaking ties within an L1 block. It selects `block_number`, `message_hash`, `transaction_hash` and `timestamp`.

    ## Parameters
    - `address_hash`: `nil` for all deposits, or an address to take the deposits it sent or received.
    - `paging_key`: `nil`, or the `{block_number, message_hash}` of the last deposit of the previous page.
    - `limit`: The page size.
  """
  @spec deposits_page_query(Hash.Address.t() | nil, {non_neg_integer(), Hash.Full.t()} | nil, pos_integer()) ::
          Ecto.Query.t()
  def deposits_page_query(nil, paging_key, limit), do: deposit_side(nil, paging_key, limit)

  # One index range per side of the address; UNION also drops the second copy of a deposit sent to oneself
  def deposits_page_query(address_hash, paging_key, limit) do
    [sent, received] =
      for column <- [:transfer_from_address_hash, :transfer_to_address_hash],
          do: deposit_side({column, address_hash}, paging_key, limit)

    from(t in subquery(union(from(t in subquery(sent)), ^from(t in subquery(received)))),
      order_by: [desc: t.block_number, desc: t.message_hash],
      limit: ^limit
    )
  end

  defp deposit_side(address_filter, paging_key, limit) do
    from(t in __MODULE__,
      order_by: [desc: t.block_number, desc: t.message_hash],
      limit: ^limit,
      select: %{
        block_number: t.block_number,
        message_hash: t.message_hash,
        transaction_hash: t.transaction_hash,
        timestamp: t.timestamp
      }
    )
    |> where_direction(:deposit)
    |> where_address(address_filter)
    |> deposits_after(paging_key)
  end

  defp deposits_after(query, nil), do: query

  # A row comparison lets Postgres start the index range right at the page key
  defp deposits_after(query, {block_number, message_hash}) do
    where(
      query,
      [t],
      fragment(
        "(?, ?) < (?, ?)",
        t.block_number,
        t.message_hash,
        type(^block_number, :integer),
        type(^message_hash, Hash.Full)
      )
    )
  end

  @doc """
    Forms the query of a page of v1 withdrawals, by nonce descending, selecting the whole rows.

    ## Parameters
    - `address_hash`: `nil` for all withdrawals, or an address to take the withdrawals it sent or received.
    - `paging_key`: `nil`, or the nonce of the last withdrawal of the previous page.
    - `limit`: The page size.
  """
  @spec withdrawals_page_query(Hash.Address.t() | nil, non_neg_integer() | Decimal.t() | nil, pos_integer()) ::
          Ecto.Query.t()
  def withdrawals_page_query(nil, paging_key, limit), do: withdrawal_side(nil, paging_key, limit)

  def withdrawals_page_query(address_hash, paging_key, limit) do
    [sent, received] =
      for column <- [:transfer_from_address_hash, :transfer_to_address_hash],
          do: withdrawal_side({column, address_hash}, paging_key, limit)

    from(t in subquery(union(from(t in subquery(sent)), ^from(t in subquery(received)))),
      order_by: [desc: t.nonce],
      limit: ^limit
    )
  end

  defp withdrawal_side(address_filter, paging_key, limit) do
    query =
      from(t in __MODULE__, order_by: [desc: t.nonce], limit: ^limit)
      |> where_direction(:withdrawal)
      |> where_address(address_filter)

    if is_nil(paging_key), do: query, else: where(query, [t], t.nonce < ^paging_key)
  end

  @doc """
    Tells whether a v1 deposit of MNT to an address may have arrived on L2 by the given block. It is a reason to doubt
    other data, so the rows that are not validated count too, and so do a deposit without a known relay and an address
    with more deposits than are worth reading.

    ## Parameters
    - `address_hash`: The recipient on L2.
    - `block_number`: The L2 block number.
    - `options`: `[api?: true]` to read from the replica.
  """
  @spec mnt_deposit_arrived_by?(Hash.Address.t(), non_neg_integer(), keyword()) :: boolean()
  def mnt_deposit_arrived_by?(address_hash, block_number, options \\ []) do
    deposits =
      from(t in __MODULE__,
        order_by: [asc: t.block_number, asc: t.message_hash],
        limit: @max_checked_deposits,
        select: %{transfer_type: t.transfer_type, message_hash: t.message_hash}
      )
      |> where_direction(:deposit)
      |> where_address({:transfer_to_address_hash, address_hash})

    arrivals =
      from(d in subquery(deposits),
        left_join: relay in MessageRelay,
        on: relay.message_hash == d.message_hash and relay.event_type == :RelayedMessage and relay.chain == :l2,
        select: {d.transfer_type, relay.block_number}
      )
      |> select_repo(options).all()

    length(arrivals) >= @max_checked_deposits or
      Enum.any?(arrivals, fn {transfer_type, relay_block_number} ->
        transfer_type == :mnt and (is_nil(relay_block_number) or relay_block_number <= block_number)
      end)
  end

  @doc """
    Returns the number of v1 deposits or withdrawals, or 0 while the v1 history is not served.

    ## Parameters
    - `direction`: `:deposit` or `:withdrawal`.
    - `address_hash`: `nil` for all of them, or an address to count the ones it sent or received.
    - `options`: `[api?: true]` to read from the replica.
  """
  @spec count(:deposit | :withdrawal, Hash.Address.t() | nil, keyword()) :: non_neg_integer()
  def count(direction, address_hash, options \\ []) do
    if served?(options), do: served_count(direction, address_hash, select_repo(options)), else: 0
  end

  # The validation found the withdrawal nonces without a gap, so their span is their number: two primary key probes
  # instead of reading the hundreds of thousands of entries of mainnet
  defp served_count(:withdrawal, nil, repo) do
    from(t in __MODULE__, select: {min(t.nonce), max(t.nonce)})
    |> where_direction(:withdrawal)
    |> repo.one()
    |> case do
      {nil, nil} -> 0
      {min, max} -> max |> Decimal.sub(min) |> Decimal.to_integer() |> Kernel.+(1)
    end
  end

  # Deposit nonces may skip (the L1 queue also took direct enqueues), so the deposits are counted
  defp served_count(:deposit, nil, repo) do
    __MODULE__
    |> where_direction(:deposit)
    |> repo.aggregate(:count)
  end

  # The messages an address sent or received. Each side is counted from its own index alone, which holds what tells the
  # messages apart, and UNION drops the second copy of a message to oneself. A count of `from = a OR to = a` reads a
  # table page for each message of the address: tens of thousands for a heavy mainnet address, seconds on a cold cache.
  defp served_count(direction, address_hash, repo) do
    [sent, received] =
      for column <- [:transfer_from_address_hash, :transfer_to_address_hash] do
        __MODULE__
        |> where_direction(direction)
        |> where_address({column, address_hash})
        |> select_key(direction)
      end

    repo.one(from(t in subquery(union(sent, ^received)), select: count()))
  end

  defp select_key(query, :deposit),
    do: select(query, [t], %{block_number: t.block_number, message_hash: t.message_hash})

  defp select_key(query, :withdrawal), do: select(query, [t], %{nonce: t.nonce})

  # A literal, so that the partial indexes of the direction serve any plan, generic ones included
  defp where_direction(query, :deposit), do: where(query, [t], fragment("? = 'deposit'", t.direction))
  defp where_direction(query, :withdrawal), do: where(query, [t], fragment("? = 'withdrawal'", t.direction))

  defp where_address(query, nil), do: query
  defp where_address(query, {column, address_hash}), do: where(query, [t], field(t, ^column) == ^address_hash)

  @doc """
    Inserts rows, replacing the stored row of the same direction and nonce, so that the backfill can repeat a range.
    Values are cast to the field types first, so hashes may be 0x strings and amounts integers; a value its field
    cannot take raises `Ecto.InvalidChangesetError` rather than being written as NULL. Returns the number of rows
    written.
  """
  @spec upsert_all([map()]) :: non_neg_integer()
  def upsert_all([]), do: 0

  def upsert_all(rows) do
    now = DateTime.utc_now()

    entries =
      Enum.map(rows, fn row ->
        %__MODULE__{}
        |> cast(row, @fields)
        |> apply_action!(:insert)
        |> Map.take(@fields)
        |> Map.merge(%{inserted_at: now, updated_at: now})
      end)

    {count, _} =
      Repo.insert_all(__MODULE__, entries,
        on_conflict: {:replace_all_except, [:direction, :nonce, :inserted_at]},
        conflict_target: [:direction, :nonce],
        timeout: :infinity
      )

    count
  end
end
