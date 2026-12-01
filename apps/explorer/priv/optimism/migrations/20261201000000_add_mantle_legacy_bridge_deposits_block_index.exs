defmodule Explorer.Repo.Optimism.Migrations.AddMantleLegacyBridgeDepositsBlockIndex do
  use Ecto.Migration

  # The explorer's deposits list pages through all v1 deposits by (block_number, message_hash). A plain build: only the
  # one-off backfill writes the table, and it reads only the deposit rows, tens of thousands on mainnet.
  def change do
    create(
      index(:mantle_legacy_bridge_transfers, [:block_number, :message_hash],
        name: :mantle_legacy_bridge_deposits_block_index,
        where: "direction = 'deposit'"
      )
    )
  end
end
