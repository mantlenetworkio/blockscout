# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.Address.FundedBy do
  @moduledoc """
  This module defines the schema for the transfer that first funded an address.
  """
  require OpenApiSpex

  alias BlockScoutWeb.Schemas.API.V2.{Address, General}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AddressFundedBy",
    description: "The first native coin transfer received by an externally owned account",
    type: :object,
    properties: %{
      funded_by: %Schema{
        type: :object,
        nullable: true,
        description: "null for a contract, and when there is no such transfer or it cannot be determined",
        properties: %{
          from: Address,
          transaction_hash: General.FullHash,
          block_number: %Schema{type: :integer, minimum: 0},
          timestamp: General.Timestamp,
          value: General.IntegerString
        },
        required: [:from, :transaction_hash, :block_number, :timestamp, :value],
        additionalProperties: false
      }
    },
    required: [:funded_by],
    additionalProperties: false
  })
end
