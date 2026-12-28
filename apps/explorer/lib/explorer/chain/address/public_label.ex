# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Address.PublicLabel do
  @moduledoc """
  Public names of well-known addresses: exchanges, bridges, protocols and system contracts.

  The names are in `priv/address_labels.json` and are compiled into the module, so adding them to a response
  costs one lookup in a constant map: no query, no request and no process. A change of the file takes effect
  with the next release.

  An entry of the file has:

  * `address` - lowercase address hash, once per file.
  * `name` - name to display. The numbers of exchange wallets ("Bybit 1") are our own, so they differ from other
    explorers. A number never changes and is not reused: a new wallet gets the next one.
  * `chain_ids` - chains the name is valid on. An entry without it is valid on every chain, which suits only the
    system contracts that each Mantle chain has at the same address.
  * `source` - public page that attributes the address to its owner.
  """

  @labels_path "priv/address_labels.json"
  @external_resource @labels_path

  @labels @labels_path
          |> File.read!()
          |> Jason.decode!()
          |> Map.new(fn %{"address" => address, "name" => name} = entry ->
            tag = %{"slug" => "public-label", "name" => name, "tagType" => "name", "ordinal" => 10, "meta" => %{}}

            {address, {entry["chain_ids"] && Enum.map(entry["chain_ids"], &to_string/1), tag}}
          end)

  @doc """
  Adds the public name of an address, if it has one, to the metadata tags of its API representation.

  The name goes before the tags of the Metadata service, because clients display the first tag of type `name`.
  """
  @spec put(%{required(String.t()) => any()}) :: %{required(String.t()) => any()}
  def put(%{"hash" => hash} = address) do
    with {chain_ids, tag} <- Map.get(@labels, String.downcase(hash)),
         true <- is_nil(chain_ids) or to_string(Application.get_env(:block_scout_web, :chain_id)) in chain_ids do
      Map.update!(address, "metadata", &add_tag(&1, tag))
    else
      _ -> address
    end
  end

  defp add_tag(nil, tag), do: %{"tags" => [tag]}
  defp add_tag(%{"tags" => tags} = metadata, tag), do: %{metadata | "tags" => [tag | tags]}
end
