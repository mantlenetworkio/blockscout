# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.Complexity do
  @moduledoc """
  Complexity of GraphQL fields.
  """

  @doc """
  Complexity of a Relay connection: the complexity of a node times the number of requested nodes.

  Takes the number from the argument that `Absinthe.Relay.Connection` takes it from. Both factors count as at least
  one, because the resolver runs also without a valid number, and loads all requested nodes also for a selection of
  only `__typename`, which has no complexity.
  """
  @spec connection(map(), non_neg_integer()) :: pos_integer()
  def connection(params, child_complexity), do: max(size(params), 1) * max(child_complexity, 1)

  defp size(%{first: first}) when is_integer(first), do: first
  defp size(%{last: last}) when is_integer(last), do: last
  defp size(_params), do: 0
end
