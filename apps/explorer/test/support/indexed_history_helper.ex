# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.IndexedHistoryHelper do
  @moduledoc """
    Sets the cached state that tells how much of the chain history is indexed.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Chain.Cache.Counters.{BlocksCount, PendingBlockOperationCount, PendingTransactionOperationCount}

  @counters [BlocksCount, PendingBlockOperationCount, PendingTransactionOperationCount]

  @doc """
    Makes the whole history look indexed, internal transactions included, until the end of the test.
  """
  def set_history_indexed do
    Enum.each(@counters, &restart/1)

    set_internal_transactions_address_ids_ready(true)
    BlocksCount.set_count(1_000_000)
    set_pending_blocks_count(0)

    on_exit(fn ->
      set_internal_transactions_address_ids_ready(false)
      Enum.each(@counters, &restart/1)
    end)
  end

  @doc """
    Sets how many blocks wait for their internal transactions, whichever way those are requested.
  """
  def set_pending_blocks_count(count) do
    PendingBlockOperationCount.set_count(count)
    PendingTransactionOperationCount.set_count(count)
  end

  @doc """
    Sets whether the internal transactions can be looked up by address id.
  """
  def set_internal_transactions_address_ids_ready(value) do
    BackgroundMigrations.set_heavy_indexes_create_address_ids_internal_transactions_indexes_finished(value)
    BackgroundMigrations.set_fill_internal_transactions_address_ids_finished(value)
  end

  defp restart(counter) do
    Supervisor.terminate_child(Explorer.Supervisor, counter.child_id())
    Supervisor.restart_child(Explorer.Supervisor, counter.child_id())
  end
end
