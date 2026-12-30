# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.ScaledUi.TimelineReader do
  @moduledoc """
  Reads from the database only the part of an ERC-8056 multiplier timeline that is needed.

  A contract can emit any number of multiplier events, so nothing that runs for a batch of blocks or for a request may
  read all of them. A timeline is resumed from the last events before a block instead, see
  `Explorer.Chain.ScaledUi.Timeline.summarize/4`.
  """

  import Ecto.Query

  alias Explorer.Chain.{Hash, ScaledUiMultiplierUpdate}
  alias Explorer.Chain.ScaledUi.{Timeline, TokenState}
  alias Explorer.Chain.ScaledUi.Timeline.Summary

  # An overwrite pair needs two events. Timelines with fewer events than this do not depend on the persisted state.
  @last_events 10

  @points_chunk_size 500
  @page_size 100
  @stream_rows 1_000

  @timeout :timer.minutes(1)

  @type token_hash :: Hash.Address.t() | String.t()
  @typedoc "Lower case string of a token contract address hash."
  @type token_key :: String.t()
  @type position :: {block_number :: integer(), log_index :: integer()}
  @type changed_blocks :: {first_block :: integer(), last_block :: integer() | nil}

  @doc "Returns the summaries of all the events of the tokens before the given positions."
  @spec summaries_before(module(), [{token_hash(), position()}], keyword()) :: %{
          {token_key(), position()} => Summary.t()
        }
  def summaries_before(repo, token_positions, options \\ [])
  def summaries_before(_repo, [], _options), do: %{}

  def summaries_before(repo, token_positions, options) do
    last_events =
      from(event in canonical_events(),
        where: event.token_contract_address_hash == parent_as(:position).token_hash,
        where:
          fragment(
            "ROW(?, ?) < ROW(?, ?)",
            event.block_number,
            event.log_index,
            parent_as(:position).block_number,
            parent_as(:position).log_index
          ),
        order_by: [desc: event.block_number, desc: event.log_index],
        limit: @last_events
      )

    # the state and the events have to come from the same snapshot
    query =
      from(position in subquery(positions(token_positions)),
        as: :position,
        left_join: state in TokenState,
        on: state.token_contract_address_hash == position.token_hash,
        left_lateral_join: event in subquery(last_events),
        on: true,
        select: {position, state, event}
      )

    query
    |> repo.all(timeout: timeout(options))
    |> Enum.group_by(fn {position, _state, _event} ->
      {key(position.token_hash), {position.block_number, position.log_index}}
    end)
    |> Map.new(fn {{_token_key, position} = token_position, [{_position, state, _event} | _] = rows} ->
      events = for {_position, _state, event} <- rows, event, do: event

      {token_position, Timeline.summarize(events, length(events) < @last_events, state, position)}
    end)
  end

  @doc "Returns the events of the tokens in a range of blocks."
  @spec events_between(module(), [token_hash()], integer(), integer(), keyword()) :: %{
          token_key() => [ScaledUiMultiplierUpdate.t()]
        }
  def events_between(repo, token_hashes, from_block, to_block, options \\ []) do
    from(event in canonical_events(),
      where: event.token_contract_address_hash in ^token_hashes,
      where: event.block_number >= ^from_block and event.block_number <= ^to_block
    )
    |> repo.all(timeout: timeout(options))
    |> Enum.group_by(&key(&1.token_contract_address_hash))
  end

  @doc """
  Returns the trusted multipliers of the tokens immediately before the given points.

  They are unknown after an event that breaks the timeline, and in long timelines from the start of its block on.
  """
  @spec multipliers_at(module(), [{token_hash(), Timeline.point()}], keyword()) :: %{
          {token_key(), Timeline.point()} => Decimal.t() | nil
        }
  def multipliers_at(repo, token_points, options \\ []) do
    token_points
    |> Enum.chunk_every(@points_chunk_size)
    |> Enum.flat_map(fn token_points ->
      token_positions =
        Enum.map(token_points, fn {token_hash, {block_number, log_index, _timestamp}} ->
          {key(token_hash), {block_number, log_index}}
        end)

      summaries = summaries_before(repo, token_positions, options)

      Enum.zip_with(token_points, token_positions, fn {_token_hash, point}, {token_key, _position} = token_position ->
        multipliers = Timeline.multipliers_at([], [point], Map.fetch!(summaries, token_position))
        {{token_key, point}, Map.fetch!(multipliers, point)}
      end)
    end)
    |> Map.new()
  end

  @doc """
  Returns the summaries of the whole timelines after events in the given blocks were added or removed.

  Only the events from the first changed block on are replayed, and only until the result is known, see
  `Explorer.Chain.ScaledUi.Timeline.replay_page/4`. The states have to be the ones from before the change. The last
  changed block is `nil` if all the later events can be new.
  """
  @spec replay_changed(module(), [{TokenState.t(), changed_blocks()}], keyword()) :: %{token_key() => Summary.t()}
  def replay_changed(repo, changed_states, options \\ []) do
    token_positions =
      Enum.map(changed_states, fn {state, {first_block, _last_block}} ->
        {key(state.token_contract_address_hash), {first_block, 0}}
      end)

    summaries = summaries_before(repo, token_positions, options)
    changed_events = changed_events(repo, changed_states, options)
    later_events = first_later_events(repo, changed_states, options)

    changed_states
    |> Enum.zip(token_positions)
    |> Map.new(fn {{state, {_first_block, last_block}}, {token_key, _position} = token_position} ->
      summary = Map.fetch!(summaries, token_position)
      later_events = Map.get(later_events, token_key, [])
      events = Map.get(changed_events, token_key, []) ++ later_events

      if length(later_events) < @page_size,
        do: {token_key, Timeline.replay(events, summary)},
        else: {token_key, replay_long(repo, events, summary, {state, last_block}, options)}
    end)
  end

  defp replay_long(repo, first_events, summary, {state, last_changed_block}, options) do
    case Timeline.replay_page(first_events, summary, state, last_changed_block) do
      {:halt, summary} ->
        summary

      {:cont, summary, unreplayed_events} ->
        {:ok, {summary, unreplayed_events}} =
          repo.transaction(
            fn ->
              state.token_contract_address_hash
              |> events_after(List.last(first_events))
              |> repo.stream(max_rows: @stream_rows, timeout: timeout(options))
              |> Stream.chunk_every(@stream_rows)
              |> Enum.reduce_while({summary, unreplayed_events}, &replay_chunk(&1, &2, state, last_changed_block))
            end,
            timeout: timeout(options)
          )

        Timeline.replay(unreplayed_events, summary)
    end
  end

  defp events_after(token_hash, %{block_number: block_number, log_index: log_index}) do
    from(event in canonical_events(),
      where: event.token_contract_address_hash == ^token_hash,
      where: fragment("ROW(?, ?) > ROW(?, ?)", event.block_number, event.log_index, ^block_number, ^log_index),
      order_by: [asc: event.block_number, asc: event.log_index]
    )
  end

  defp replay_chunk(events, {summary, unreplayed_events}, state, last_changed_block) do
    case Timeline.replay_page(unreplayed_events ++ events, summary, state, last_changed_block) do
      {:halt, summary} -> {:halt, {summary, []}}
      {:cont, summary, unreplayed_events} -> {:cont, {summary, unreplayed_events}}
    end
  end

  # the number of these events is limited by the size of the change
  defp changed_events(repo, changed_states, options) do
    changed_blocks =
      for {state, {first_block, last_block}} when is_integer(last_block) <- changed_states,
          do: {state.token_contract_address_hash, first_block, last_block}

    from(event in canonical_events(),
      where: event.token_contract_address_hash == parent_as(:range).token_hash,
      where: event.block_number >= parent_as(:range).first_block,
      where: event.block_number <= parent_as(:range).last_block
    )
    |> events_in_ranges(repo, changed_blocks, options)
  end

  defp first_later_events(repo, changed_states, options) do
    later_blocks =
      Enum.map(changed_states, fn {state, {first_block, last_block}} ->
        {state.token_contract_address_hash, if(last_block, do: last_block + 1, else: first_block), nil}
      end)

    from(event in canonical_events(),
      where: event.token_contract_address_hash == parent_as(:range).token_hash,
      where: event.block_number >= parent_as(:range).first_block,
      order_by: [asc: event.block_number, asc: event.log_index],
      limit: @page_size
    )
    |> events_in_ranges(repo, later_blocks, options)
  end

  defp events_in_ranges(_events, _repo, [], _options), do: %{}

  defp events_in_ranges(events, repo, ranges, options) do
    ranges =
      from(
        range in fragment(
          "(SELECT unnest(?::bytea[]) AS token_hash, unnest(?::bigint[]) AS first_block, unnest(?::bigint[]) AS last_block)",
          ^Enum.map(ranges, fn {token_hash, _first_block, _last_block} -> dump_hash!(token_hash) end),
          ^Enum.map(ranges, fn {_token_hash, first_block, _last_block} -> first_block end),
          ^Enum.map(ranges, fn {_token_hash, _first_block, last_block} -> last_block end)
        ),
        select: %{
          token_hash: type(range.token_hash, Hash.Address),
          first_block: range.first_block,
          last_block: range.last_block
        }
      )

    from(range in subquery(ranges),
      as: :range,
      inner_lateral_join: event in subquery(events),
      on: true,
      order_by: [asc: event.block_number, asc: event.log_index],
      select: event
    )
    |> repo.all(timeout: timeout(options))
    |> Enum.group_by(&key(&1.token_contract_address_hash))
  end

  defp positions(token_positions) do
    token_positions = Enum.uniq(token_positions)

    from(
      position in fragment(
        "(SELECT unnest(?::bytea[]) AS token_hash, unnest(?::bigint[]) AS block_number, unnest(?::integer[]) AS log_index)",
        ^Enum.map(token_positions, fn {token_hash, _position} -> dump_hash!(token_hash) end),
        ^Enum.map(token_positions, fn {_token_hash, {block_number, _log_index}} -> block_number end),
        ^Enum.map(token_positions, fn {_token_hash, {_block_number, log_index}} -> log_index end)
      ),
      select: %{
        token_hash: type(position.token_hash, Hash.Address),
        block_number: position.block_number,
        log_index: position.log_index
      }
    )
  end

  defp canonical_events do
    from(event in ScaledUiMultiplierUpdate, join: block in assoc(event, :block), where: block.consensus == true)
  end

  defp timeout(options), do: Keyword.get(options, :timeout, @timeout)

  defp dump_hash!(token_hash) do
    {:ok, hash} = Hash.Address.cast(token_hash)
    {:ok, bytes} = Hash.Address.dump(hash)
    bytes
  end

  defp key(token_hash), do: token_hash |> to_string() |> String.downcase()
end
