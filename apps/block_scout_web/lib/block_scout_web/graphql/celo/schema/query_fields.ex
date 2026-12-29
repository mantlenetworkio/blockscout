# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.Celo.QueryFields do
  @moduledoc """
  Query fields for the CELO schema.
  """

  alias BlockScoutWeb.GraphQL.Celo.Resolvers.TokenTransferTransaction
  alias BlockScoutWeb.GraphQL.Complexity

  use Absinthe.Schema.Notation
  use Absinthe.Relay.Schema, :modern

  defmacro generate do
    quote do
      @desc "Gets token transfer transactions."
      connection field(:token_transfer_txs, node_type: :transfer_transaction) do
        arg(:address_hash, :address_hash)
        arg(:count, :integer)

        resolve(&TokenTransferTransaction.get_by/3)

        complexity(&Complexity.connection/2)
      end
    end
  end
end
