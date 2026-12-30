defmodule Explorer.Chain.ScaledUi.Reader do
  @moduledoc "Provides trusted ERC-8056 values for read paths."

  import Ecto.Query, only: [from: 2, limit: 2, reverse_order: 1, where: 3]

  alias Explorer.Chain.{Block, Hash, ScaledUiMultiplierUpdate}
  alias Explorer.Chain.ScaledUi.{Timeline, TokenState}

  @multiplier_scale 1_000_000_000_000_000_000

  # how many events are searched for the active one before a pending schedule, at least a page
  @last_events 100

  @max_block_number 9_223_372_036_854_775_807
  @max_log_index 2_147_483_647

  @spec canonical_head_timestamp(module()) :: Decimal.t()
  def canonical_head_timestamp(repo) do
    case repo.one(canonical_head_query()) do
      %{timestamp: timestamp} -> decimal_timestamp(timestamp)
      _no_canonical_head -> Decimal.new(0)
    end
  end

  @doc """
  Returns a page of canonical multiplier events, the newest first, with their display statuses, and the status of the
  whole timeline.
  """
  @spec multiplier_updates_page(module(), Hash.Address.t(), {integer(), integer()} | nil, pos_integer()) ::
          {[{ScaledUiMultiplierUpdate.t(), String.t()}], String.t() | nil}
  def multiplier_updates_page(repo, token_contract_address_hash, cursor, limit) do
    {last_events, state, head_timestamp} = canonical_multiplier_updates_snapshot(repo, token_contract_address_hash)

    page =
      if cursor,
        do: events_before(repo, token_contract_address_hash, cursor, limit),
        else: last_events |> Enum.reverse() |> Enum.take(limit)

    # Only the active and the pending event have another status than superseded. They are among the last ones.
    {summary, statuses} =
      case last_events do
        [] -> Timeline.classify_events([], head_timestamp)
        _ -> classify_last_events(last_events, state, head_timestamp)
      end

    {Enum.map(page, &{&1, Map.get(statuses, {&1.block_number, &1.log_index}, "superseded")}), summary.timeline_status}
  end

  defp classify_last_events(last_events, state, head_timestamp) do
    summary =
      Timeline.summarize(
        last_events,
        length(last_events) < @last_events,
        state,
        {List.last(last_events).block_number + 1, 0}
      )

    Timeline.classify_events(last_events, summary, head_timestamp)
  end

  defp events_before(repo, token_contract_address_hash, {block_number, log_index}, limit) do
    block_number = min(block_number, @max_block_number)
    log_index = min(log_index, @max_log_index)

    token_contract_address_hash
    |> ScaledUiMultiplierUpdate.canonical_by_token_query()
    |> where(
      [update],
      fragment("ROW(?, ?) < ROW(?, ?)", update.block_number, update.log_index, ^block_number, ^log_index)
    )
    |> reverse_order()
    |> limit(^limit)
    |> repo.all()
  end

  @doc "Returns the last canonical multiplier events, their token state and canonical head from one database snapshot."
  @spec canonical_multiplier_updates_snapshot(module(), Hash.Address.t()) ::
          {[ScaledUiMultiplierUpdate.t()], TokenState.t() | nil, Decimal.t()}
  def canonical_multiplier_updates_snapshot(repo, token_contract_address_hash) do
    events_query =
      token_contract_address_hash
      |> ScaledUiMultiplierUpdate.canonical_by_token_query()
      |> Ecto.Query.exclude(:preload)
      |> reverse_order()
      |> limit(@last_events)

    query =
      from([update, block] in events_query,
        left_join: state in TokenState,
        on: state.token_contract_address_hash == update.token_contract_address_hash,
        cross_join: head in subquery(canonical_head_query()),
        select: {update, block, state, head.timestamp}
      )

    case repo.all(query) do
      [] ->
        {[], nil, Decimal.new(0)}

      [{_event, _block, state, head_timestamp} | _] = rows ->
        events =
          Enum.reduce(rows, [], fn {event, block, _state, _head}, events -> [%{event | block: block} | events] end)

        {events, state, decimal_timestamp(head_timestamp)}
    end
  end

  @spec current_multiplier(TokenState.t() | map() | nil, Decimal.t()) :: {:ok, Decimal.t()} | :unknown
  def current_multiplier(state, head_timestamp), do: Timeline.current_multiplier(state, head_timestamp)

  @spec scaled_amount(Decimal.t() | nil, TokenState.t() | map() | nil, Decimal.t()) :: Decimal.t() | nil
  def scaled_amount(nil, _state, _head_timestamp), do: nil

  def scaled_amount(amount, state, head_timestamp) do
    case current_multiplier(state, head_timestamp) do
      {:ok, multiplier} ->
        amount_integer = Decimal.to_integer(amount)
        multiplier_integer = Decimal.to_integer(multiplier)
        scaled_integer = div(amount_integer * multiplier_integer, @multiplier_scale)

        Decimal.new(scaled_integer)

      :unknown ->
        nil
    end
  end

  @spec pending_schedule(TokenState.t() | map(), Decimal.t()) :: {Decimal.t(), Decimal.t()} | nil
  def pending_schedule(state, head_timestamp) do
    case {Map.get(state, :pending_multiplier), Map.get(state, :pending_effective_at)} do
      {%Decimal{} = multiplier, %Decimal{} = effective_at} ->
        if Decimal.compare(effective_at, head_timestamp) == :gt, do: {multiplier, effective_at}

      _ ->
        nil
    end
  end

  defp canonical_head_query do
    from(block in Block,
      where: block.consensus == true,
      order_by: [desc: block.number],
      limit: 1,
      select: %{timestamp: block.timestamp}
    )
  end

  defp decimal_timestamp(%DateTime{} = timestamp), do: timestamp |> DateTime.to_unix() |> Decimal.new()
  defp decimal_timestamp(_timestamp), do: Decimal.new(0)
end
