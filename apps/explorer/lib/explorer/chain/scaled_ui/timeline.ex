defmodule Explorer.Chain.ScaledUi.Timeline do
  @moduledoc """
  Replays ERC-8056 multiplier events into a trusted current-state summary.

  Scheduled values are settled against block timestamps, while event anchors
  detect gaps or malformed overwrite sequences before they can affect displayed
  token amounts.
  """

  alias Explorer.Chain.ScaledUi.TokenState
  alias Explorer.Chain.ScaledUiMultiplierUpdate

  defmodule Summary do
    @moduledoc "The rebuildable state derived from a multiplier event timeline."

    @type t :: %__MODULE__{
            base_multiplier: Decimal.t() | nil,
            base_source: {integer(), integer()} | nil,
            pending_multiplier: Decimal.t() | nil,
            pending_effective_at: Decimal.t() | nil,
            pending_source: {integer(), integer()} | nil,
            timeline_status: String.t() | nil,
            tainted_from_block: integer() | nil
          }

    defstruct base_multiplier: nil,
              base_source: nil,
              pending_multiplier: nil,
              pending_effective_at: nil,
              pending_source: nil,
              timeline_status: nil,
              tainted_from_block: nil
  end

  @type event :: ScaledUiMultiplierUpdate.t() | map()
  @type point :: {block_number :: integer(), log_index :: integer(), block_timestamp :: Decimal.t()}

  @doc "Replays events in block and log order on top of the summary of the events before them."
  @spec replay([event()], Summary.t()) :: Summary.t()
  def replay(events, summary \\ %Summary{}) when is_list(events) do
    events
    |> Enum.sort_by(&event_position/1)
    |> replay_events(summary)
  end

  @doc """
  Replays one page of a longer timeline, of which only the events up to `last_changed_block` differ from the ones that
  the persisted state was built from.

  Halts with the summary of the whole timeline as soon as it is known: at the first event that breaks the timeline, or
  at an event after the changed ones that both timelines accept, because everything after it is the same in both. The
  last event is returned instead of replayed, because the next page can complete it to an overwrite pair.
  """
  @spec replay_page([event()], Summary.t(), TokenState.t() | nil, integer() | nil) ::
          {:cont, Summary.t(), [event()]} | {:halt, Summary.t()}
  def replay_page(_events, %Summary{timeline_status: "tainted"} = summary, _state, _last_changed_block),
    do: {:halt, summary}

  def replay_page([event, _next_event | _] = events, summary, state, last_changed_block) do
    {summary, later_events} = replay_next(events, summary)

    if rejoined?(summary, event, state, last_changed_block),
      do: {:halt, state_summary(state)},
      else: replay_page(later_events, summary, state, last_changed_block)
  end

  def replay_page(events, summary, _state, _last_changed_block), do: {:cont, summary, events}

  @doc "Returns the summary that is persisted in a token state."
  @spec state_summary(TokenState.t() | nil) :: Summary.t()
  def state_summary(nil), do: %Summary{}

  def state_summary(state) do
    struct(
      Summary,
      Map.take(state, [
        :base_multiplier,
        :pending_multiplier,
        :pending_effective_at,
        :timeline_status,
        :tainted_from_block
      ])
    )
  end

  @doc """
  Returns the summary of all the events before a block and log position from only the last ones of them.

  Without the events before `last_events` (`complete?` is false), the persisted state of the token has to confirm that
  the timeline is intact up to the position. The last schedule then holds the whole summary: every event repeats the
  multiplier it replaces. A replaced multiplier of zero counts as unknown, as the event does not tell whether a
  multiplier was ever in effect.
  """
  @spec summarize([event()], boolean(), TokenState.t() | nil, {integer(), integer()}) :: Summary.t()
  def summarize(last_events, true, _state, _position), do: replay(last_events)

  def summarize(last_events, false, state, position) do
    with true <- intact_before?(state, position),
         {later_events, [updated | earlier_events]} <-
           last_events
           |> Enum.sort_by(&event_position/1, :desc)
           |> Enum.split_while(&(Map.get(&1, :event_type) != "updated")) do
      old_multiplier = Map.get(updated, :old_multiplier)

      %Summary{
        base_multiplier: if(decimal_equal?(old_multiplier, Decimal.new(0)), do: nil, else: old_multiplier),
        base_source: settled_source(earlier_events, updated)
      }
      |> mark_ok()
      |> schedule(
        Map.get(updated, :new_multiplier),
        Map.get(updated, :effective_at),
        event_timestamp(updated),
        schedule_source(updated, later_events)
      )
    else
      _ -> %{state_summary(state) | timeline_status: "tainted"}
    end
  end

  @doc "Returns the settled summary and the display status for each event position."
  @spec classify_events([event()], Decimal.t()) :: {Summary.t(), map()}
  def classify_events(events, head_timestamp) when is_list(events),
    do: classify_events(events, replay(events), head_timestamp)

  @doc "Same as `classify_events/2`, for the last events of a timeline with a known summary."
  @spec classify_events([event()], Summary.t(), Decimal.t()) :: {Summary.t(), map()}
  def classify_events(events, summary, head_timestamp) when is_list(events) do
    settled = settle(summary, head_timestamp)

    {settled, Map.new(events, &{event_position(&1), event_status(&1, settled)})}
  end

  @doc "Returns the trusted multiplier immediately before a block and log position."
  @spec multiplier_at([event()], integer(), integer(), Decimal.t()) :: Decimal.t() | nil
  def multiplier_at(events, block_number, log_index, block_timestamp) when is_list(events) do
    point = {block_number, log_index, block_timestamp}

    events |> multipliers_at([point]) |> Map.fetch!(point)
  end

  @doc """
  Returns the trusted multiplier immediately before each of the `{block_number, log_index, block_timestamp}` points.

  The events are sorted and replayed once for all the points, because a contract can emit any number of them. The
  replay starts from the summary of the events before the given ones.
  """
  @spec multipliers_at([event()], [point()], Summary.t()) :: %{point() => Decimal.t() | nil}
  def multipliers_at(events, points, summary \\ %Summary{}) when is_list(events) and is_list(points) do
    events
    |> Enum.sort_by(&event_position/1)
    |> replay_to_points(Enum.sort_by(points, &point_position/1), summary, %{})
  end

  @doc "Returns a state summary's multiplier at the supplied canonical head timestamp."
  @spec current_multiplier(TokenState.t() | map() | nil, Decimal.t()) :: {:ok, Decimal.t()} | :unknown
  def current_multiplier(nil, _head_timestamp), do: :unknown

  def current_multiplier(state, head_timestamp) do
    with "ok" <- Map.get(state, :timeline_status),
         %Decimal{} = base_multiplier <- Map.get(state, :base_multiplier) do
      current_multiplier_from_trusted_state(state, base_multiplier, head_timestamp)
    else
      _ -> :unknown
    end
  end

  defp replay_to_points(_events, [], _summary, multipliers), do: multipliers

  defp replay_to_points([], points, summary, multipliers), do: put_multipliers(multipliers, points, summary)

  defp replay_to_points([event | _] = events, points, summary, multipliers) do
    {reached, points} = Enum.split_while(points, &(point_position(&1) <= event_position(event)))
    multipliers = put_multipliers(multipliers, reached, summary)
    {summary, later_events} = replay_next(events, summary)

    replay_to_points(later_events, points, summary, multipliers)
  end

  defp put_multipliers(multipliers, points, summary) do
    Enum.reduce(points, multipliers, fn {_block_number, _log_index, block_timestamp} = point, multipliers ->
      settled = settle(summary, block_timestamp)
      Map.put(multipliers, point, if(settled.timeline_status == "ok", do: settled.base_multiplier))
    end)
  end

  defp replay_events([], summary), do: summary

  defp replay_events(events, summary) do
    case replay_next(events, summary) do
      {%Summary{timeline_status: "tainted"} = tainted, _later_events} -> tainted
      {summary, later_events} -> replay_events(later_events, summary)
    end
  end

  # replays one event or overwrite pair and returns the events after it
  defp replay_next(events, %Summary{timeline_status: "tainted"} = summary), do: {summary, tl(events)}

  defp replay_next([event | later_events], summary) do
    summary = settle(summary, event_timestamp(event))

    case later_events do
      [second | rest] ->
        if overwrite_pair?(event, second),
          do: {apply_overwrite_pair(summary, event, second), rest},
          else: {apply_single_event(summary, event), later_events}

      [] ->
        {apply_single_event(summary, event), []}
    end
  end

  defp apply_single_event(summary, %{event_type: "updated"} = event), do: apply_updated(summary, event)
  defp apply_single_event(summary, event), do: taint(summary, event)

  defp apply_updated(%Summary{} = summary, event) do
    cond do
      not valid_base_anchor?(summary, Map.get(event, :old_multiplier)) ->
        taint(summary, event)

      not is_nil(summary.pending_multiplier) ->
        taint(summary, event)

      true ->
        summary
        |> mark_ok()
        |> schedule(
          Map.get(event, :new_multiplier),
          Map.get(event, :effective_at),
          event_timestamp(event),
          event
        )
    end
  end

  defp apply_overwrite_pair(summary, first, second) do
    {updated, overwritten} = order_pair(first, second)

    if valid_base_anchor?(summary, Map.get(updated, :old_multiplier)) and
         valid_pending_anchor?(summary, overwritten) and
         same_schedule?(updated, overwritten) do
      summary
      |> mark_ok()
      |> schedule(
        Map.get(updated, :new_multiplier),
        Map.get(updated, :effective_at),
        event_timestamp(updated),
        second
      )
    else
      taint(summary, first)
    end
  end

  defp overwrite_pair?(first, second) do
    MapSet.new([Map.get(first, :event_type), Map.get(second, :event_type)]) ==
      MapSet.new(["updated", "overwritten"]) and
      Map.get(first, :transaction_hash) == Map.get(second, :transaction_hash) and
      Map.get(first, :block_number) == Map.get(second, :block_number) and
      Map.get(second, :log_index) == Map.get(first, :log_index) + 1
  end

  # the state does not tell which event of the block has broken the timeline
  defp intact_before?(%{timeline_status: "ok"}, _position), do: true
  defp intact_before?(%{tainted_from_block: block}, position) when is_integer(block), do: {block, 0} >= position
  defp intact_before?(_state, _position), do: false

  defp rejoined?(%Summary{timeline_status: "ok"}, %{block_number: block_number}, state, last_changed_block)
       when is_integer(last_changed_block) and block_number > last_changed_block,
       do: intact_before?(state, {block_number + 1, 0})

  defp rejoined?(_summary, _event, _state, _last_changed_block), do: false

  # In an intact timeline a schedule that is not in effect at the next update is overwritten by it. Takes the events
  # from the newest to the oldest one.
  defp settled_source(events, next_updated) do
    case Enum.split_while(events, &(Map.get(&1, :event_type) != "updated")) do
      {later_events, [updated | earlier_events]} ->
        if decimal_lte?(Map.get(updated, :effective_at), event_timestamp(next_updated)),
          do: updated |> schedule_source(later_events) |> event_position(),
          else: settled_source(earlier_events, updated)

      {_events, []} ->
        nil
    end
  end

  # an overwrite pair is identified by its second event
  defp schedule_source(updated, later_events) do
    follower = List.last(later_events)

    if follower && overwrite_pair?(updated, follower) && same_schedule?(updated, follower),
      do: follower,
      else: updated
  end

  defp order_pair(%{event_type: "updated"} = updated, overwritten), do: {updated, overwritten}
  defp order_pair(overwritten, updated), do: {updated, overwritten}

  defp valid_base_anchor?(%Summary{base_multiplier: nil}, old_multiplier),
    do: decimal_equal?(old_multiplier, Decimal.new(0))

  defp valid_base_anchor?(%Summary{base_multiplier: base_multiplier}, old_multiplier),
    do: decimal_equal?(base_multiplier, old_multiplier)

  defp valid_pending_anchor?(
         %Summary{pending_multiplier: pending_multiplier, pending_effective_at: pending_effective_at},
         overwritten
       ) do
    not is_nil(pending_multiplier) and
      decimal_equal?(pending_multiplier, Map.get(overwritten, :overwritten_multiplier)) and
      decimal_equal?(pending_effective_at, Map.get(overwritten, :overwritten_effective_at))
  end

  defp same_schedule?(updated, overwritten) do
    decimal_equal?(Map.get(updated, :new_multiplier), Map.get(overwritten, :new_multiplier)) and
      decimal_equal?(Map.get(updated, :effective_at), Map.get(overwritten, :effective_at))
  end

  defp schedule(summary, new_multiplier, effective_at, block_timestamp, source_event) do
    source = event_position(source_event)

    if decimal_lte?(effective_at, block_timestamp) do
      %{
        summary
        | base_multiplier: new_multiplier,
          base_source: source,
          pending_multiplier: nil,
          pending_effective_at: nil,
          pending_source: nil
      }
    else
      %{
        summary
        | pending_multiplier: new_multiplier,
          pending_effective_at: effective_at,
          pending_source: source
      }
    end
  end

  defp settle(%Summary{pending_multiplier: nil} = summary, _at_timestamp), do: summary

  defp settle(%Summary{} = summary, at_timestamp) do
    if decimal_lte?(summary.pending_effective_at, at_timestamp) do
      %{
        summary
        | base_multiplier: summary.pending_multiplier,
          base_source: summary.pending_source,
          pending_multiplier: nil,
          pending_effective_at: nil,
          pending_source: nil
      }
    else
      summary
    end
  end

  defp mark_ok(summary), do: %{summary | timeline_status: "ok", tainted_from_block: nil}

  defp taint(summary, event) do
    %{summary | timeline_status: "tainted", tainted_from_block: Map.get(event, :block_number)}
  end

  defp current_multiplier_from_trusted_state(state, base_multiplier, head_timestamp) do
    case {Map.get(state, :pending_multiplier), Map.get(state, :pending_effective_at)} do
      {nil, nil} ->
        {:ok, base_multiplier}

      {%Decimal{} = pending_multiplier, %Decimal{} = pending_effective_at} ->
        if decimal_lte?(pending_effective_at, head_timestamp),
          do: {:ok, pending_multiplier},
          else: {:ok, base_multiplier}

      _ ->
        :unknown
    end
  end

  defp event_status(_event, %Summary{timeline_status: status}) when status != "ok", do: "superseded"

  defp event_status(event, summary) do
    position = event_position(event)

    cond do
      position == summary.pending_source -> "pending"
      position == summary.base_source -> "active"
      true -> "superseded"
    end
  end

  defp event_position(event), do: {Map.get(event, :block_number), Map.get(event, :log_index)}
  defp event_timestamp(event), do: Map.get(event, :block_timestamp)
  defp point_position({block_number, log_index, _block_timestamp}), do: {block_number, log_index}

  defp decimal_equal?(%Decimal{} = left, %Decimal{} = right), do: Decimal.equal?(left, right)
  defp decimal_equal?(_left, _right), do: false

  defp decimal_lte?(%Decimal{} = left, %Decimal{} = right), do: Decimal.compare(left, right) != :gt
  defp decimal_lte?(_left, _right), do: false
end
