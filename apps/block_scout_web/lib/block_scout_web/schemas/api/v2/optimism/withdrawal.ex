# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.Optimism.Withdrawal do
  @moduledoc """
  This module defines the schema for the Optimism Withdrawal struct.
  """
  require OpenApiSpex

  alias BlockScoutWeb.Schemas.API.V2.{AddressNullable, General}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "OptimismWithdrawal",
    description:
      "Optimism Withdrawal struct. A Mantle v1 (pre-Bedrock) withdrawal (`is_legacy`) has a version 0 nonce and no " <>
        "`MessagePassed` fields (`msg_*`), so it cannot be claimed from the explorer.",
    type: :object,
    properties: %{
      challenge_period_end: General.TimestampNullable,
      from: AddressNullable,
      is_legacy: %Schema{type: :boolean, nullable: false},
      l1_transaction_hash: General.FullHashNullable,
      l2_timestamp: General.TimestampNullable,
      l2_transaction_hash: General.FullHash,
      message_hash: General.FullHashNullable,
      msg_data: General.HexStringNullable,
      msg_eth_value: General.IntegerStringNullable,
      msg_gas_limit: General.IntegerStringNullable,
      msg_nonce: %Schema{type: :integer},
      msg_nonce_raw: General.IntegerString,
      msg_nonce_version: %Schema{type: :integer},
      msg_sender_address_hash: General.AddressHashNullable,
      msg_target_address_hash: General.AddressHashNullable,
      msg_value: General.IntegerStringNullable,
      portal_contract_address_hash: General.AddressHashNullable,
      relay_transaction_hash: General.FullHashNullable,
      status: %Schema{
        type: :string,
        enum: [
          "Waiting for state root",
          "Ready to prove",
          "Waiting a game to resolve",
          "In challenge period",
          "Ready for relay",
          "Proven",
          "Relayed",
          "Relay failed"
        ],
        nullable: false
      }
    },
    required: [
      :challenge_period_end,
      :from,
      :is_legacy,
      :l1_transaction_hash,
      :l2_timestamp,
      :l2_transaction_hash,
      :message_hash,
      :msg_data,
      :msg_gas_limit,
      :msg_nonce,
      :msg_nonce_raw,
      :msg_nonce_version,
      :msg_sender_address_hash,
      :msg_target_address_hash,
      :msg_value,
      :portal_contract_address_hash,
      :relay_transaction_hash,
      :status
    ],
    additionalProperties: false
  })
end
