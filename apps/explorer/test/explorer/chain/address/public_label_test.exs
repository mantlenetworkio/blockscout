# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Address.PublicLabelTest do
  use ExUnit.Case, async: false

  alias Explorer.Chain.Address.PublicLabel

  @entries "priv/address_labels.json" |> File.read!() |> Jason.decode!()

  # A label of one chain and a label of every chain.
  @bybit "0xf89d7b9c864f589bbF53a82105107622B35EaA40"
  @l2_standard_bridge "0x4200000000000000000000000000000000000010"

  setup do
    chain_id = Application.get_env(:block_scout_web, :chain_id)
    on_exit(fn -> Application.put_env(:block_scout_web, :chain_id, chain_id) end)

    Application.put_env(:block_scout_web, :chain_id, "5000")
  end

  describe "the label file" do
    test "has a valid address, name and source in every entry" do
      for entry <- @entries do
        assert entry["address"] =~ ~r/\A0x[0-9a-f]{40}\z/, inspect(entry)
        assert entry["name"] =~ ~r/\A\S(.*\S)?\z/, inspect(entry)
        assert String.length(entry["name"]) <= 40, inspect(entry)
        assert "https://" <> _ = entry["source"]
        assert Map.keys(entry) -- ["address", "chain_ids", "name", "source"] == [], inspect(entry)

        if Map.has_key?(entry, "chain_ids") do
          assert [_ | _] = entry["chain_ids"]
          assert Enum.all?(entry["chain_ids"], &is_integer/1), inspect(entry)
        end
      end
    end

    test "names an address once" do
      addresses = Enum.map(@entries, & &1["address"])
      assert addresses -- Enum.uniq(addresses) == []
    end

    test "gives the number of a wallet once" do
      numbered = for %{"name" => name} <- @entries, name =~ ~r/ \d+\z/, do: name
      assert "Bybit 1" in numbered
      assert numbered -- Enum.uniq(numbered) == []
    end
  end

  describe "put/1" do
    test "adds the label as a name tag" do
      assert PublicLabel.put(%{"hash" => @bybit, "metadata" => nil, "name" => nil}) == %{
               "hash" => @bybit,
               "name" => nil,
               "metadata" => %{
                 "tags" => [
                   %{"slug" => "public-label", "name" => "Bybit 1", "tagType" => "name", "ordinal" => 10, "meta" => %{}}
                 ]
               }
             }
    end

    test "puts the label before the tags of the metadata service" do
      tag = %{"slug" => "cex", "name" => "CEX", "tagType" => "generic", "ordinal" => 0, "meta" => %{}}

      assert %{"metadata" => %{"tags" => [%{"name" => "Bybit 1"}, ^tag]}} =
               PublicLabel.put(%{"hash" => @bybit, "metadata" => %{"tags" => [tag]}})
    end

    test "accepts a chain id of either type" do
      Application.put_env(:block_scout_web, :chain_id, 5000)
      assert %{"metadata" => %{"tags" => [_]}} = PublicLabel.put(%{"hash" => @bybit, "metadata" => nil})
    end

    test "leaves an address without a label unchanged" do
      address = %{"hash" => "0x000000000000000000000000000000000000dEaD", "metadata" => nil}
      assert PublicLabel.put(address) == address
    end

    test "uses the labels of the current chain only" do
      for chain_id <- ["1", "5003", nil] do
        Application.put_env(:block_scout_web, :chain_id, chain_id)

        assert PublicLabel.put(%{"hash" => @bybit, "metadata" => nil})["metadata"] == nil

        assert %{"metadata" => %{"tags" => [%{"name" => "Mantle: L2 Standard Bridge"}]}} =
                 PublicLabel.put(%{"hash" => @l2_standard_bridge, "metadata" => nil})
      end
    end
  end
end
