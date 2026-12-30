defmodule Explorer.Chain.ScaledUi.TransferPairing do
  @moduledoc """
  Deterministically pairs ERC-20 transfers with ERC-8056 UI amount events.

  Adjacent content matches are preferred. Remaining transfers use the first
  matching event in log order, and every UI event can be consumed only once.
  """

  import Explorer.Helper, only: [decode_data: 2, truncate_address_hash: 1]

  @type match_key :: {term(), term(), integer()}

  @doc "Parses one TransferWithUIAmount log into the fields used for pairing."
  @spec parse_event(map()) :: {:ok, map()} | {:error, term()}
  def parse_event(log) do
    [amount, ui_value] = decode_data(to_string(log.data), [{:uint, 256}, {:uint, 256}])

    {:ok,
     %{
       amount: Decimal.new(amount),
       block_hash: log.block_hash,
       from_address_hash: log.second_topic |> to_string() |> truncate_address_hash(),
       log_index: log.index,
       to_address_hash: log.third_topic |> to_string() |> truncate_address_hash(),
       token_contract_address_hash: log.address_hash,
       transaction_hash: log.transaction_hash,
       ui_value: Decimal.new(ui_value)
     }}
  rescue
    error in [FunctionClauseError, MatchError] -> {:error, error}
  end

  @doc "Returns transfer-keyed UI values and the number of unconsumed events."
  @spec pair([map()], [map()]) :: {%{match_key() => Decimal.t()}, non_neg_integer()}
  def pair(transfers, ui_events) do
    transfers_by_group = Enum.group_by(transfers, &group_key/1)
    ui_events_by_group = Enum.group_by(ui_events, &group_key/1)

    matches =
      Enum.reduce(transfers_by_group, %{}, fn {key, grouped_transfers}, matches ->
        Map.merge(matches, match_group(grouped_transfers, Map.get(ui_events_by_group, key, [])))
      end)

    {matches, length(ui_events) - map_size(matches)}
  end

  @doc "Builds the stable database identity used by pairing and backfill updates."
  @spec transfer_key(map()) :: match_key()
  def transfer_key(transfer) do
    {hash_key(transfer.block_hash), hash_key(transfer.transaction_hash), transfer.log_index}
  end

  defp match_group(_transfers, []), do: %{}

  # One transaction can hold thousands of both, so every step looks events up instead of scanning them.
  defp match_group(transfers, ui_events) do
    transfers = Enum.sort_by(transfers, & &1.log_index)

    {matches, unmatched_transfers, remaining_ui_events} =
      match_adjacent(transfers, Map.new(ui_events, &{&1.log_index, &1}))

    match_by_content(unmatched_transfers, Map.values(remaining_ui_events), matches)
  end

  defp match_adjacent(transfers, ui_events_by_index) do
    {matches, unmatched, ui_events_by_index} =
      Enum.reduce(transfers, {%{}, [], ui_events_by_index}, fn transfer, {matches, unmatched, ui_events_by_index} ->
        ui_event =
          [transfer.log_index - 1, transfer.log_index + 1]
          |> Enum.map(&Map.get(ui_events_by_index, &1))
          |> Enum.find(&(&1 && content_key(&1) == content_key(transfer)))

        if ui_event do
          {Map.put(matches, transfer_key(transfer), ui_event.ui_value), unmatched,
           Map.delete(ui_events_by_index, ui_event.log_index)}
        else
          {matches, [transfer | unmatched], ui_events_by_index}
        end
      end)

    {matches, Enum.reverse(unmatched), ui_events_by_index}
  end

  defp match_by_content(transfers, ui_events, matches) do
    ui_events_by_content = ui_events |> Enum.sort_by(& &1.log_index) |> Enum.group_by(&content_key/1)

    {matches, _remaining_ui_events} =
      Enum.reduce(transfers, {matches, ui_events_by_content}, fn transfer, {matches, ui_events_by_content} ->
        content_key = content_key(transfer)

        case ui_events_by_content do
          %{^content_key => [ui_event | rest]} ->
            {Map.put(matches, transfer_key(transfer), ui_event.ui_value),
             Map.put(ui_events_by_content, content_key, rest)}

          _ ->
            {matches, ui_events_by_content}
        end
      end)

    matches
  end

  defp content_key(event) do
    {hash_key(event.from_address_hash), hash_key(event.to_address_hash),
     event.amount && Decimal.to_integer(event.amount)}
  end

  defp group_key(event) do
    {
      hash_key(event.block_hash),
      hash_key(event.transaction_hash),
      hash_key(event.token_contract_address_hash)
    }
  end

  defp hash_key(hash), do: hash |> to_string() |> String.downcase()
end
