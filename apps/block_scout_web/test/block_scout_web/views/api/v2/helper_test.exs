# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.HelperTest do
  use BlockScoutWeb.ConnCase, async: true

  alias BlockScoutWeb.API.V2.Helper
  alias Explorer.Chain.Hash
  alias Explorer.Repo

  @hash_string "0x4200000000000000000000000000000000000010"
  @label "Mantle: L2 Standard Bridge"

  describe "address_with_info/2" do
    setup do
      {:ok, hash} = Hash.Address.cast(@hash_string)
      %{hash: hash}
    end

    test "names a labeled address in every form an address can have", %{hash: hash} do
      address = :address |> insert(hash: @hash_string) |> Repo.preload([:proxy_implementations])

      for {address, hash} <- [
            {address, hash},
            {address, nil},
            {nil, hash},
            {nil, @hash_string},
            {%Ecto.Association.NotLoaded{}, hash},
            {%{hash: hash}, hash}
          ] do
        assert %{"metadata" => %{"tags" => [%{"name" => @label, "tagType" => "name"}]}} =
                 Helper.address_with_info(address, hash)
      end
    end

    test "keeps the tags of the metadata service after the label", %{hash: hash} do
      tag = %{"slug" => "bridge", "name" => "Bridge", "tagType" => "generic", "ordinal" => 0, "meta" => %{}}
      address = %{build(:address, hash: hash) | metadata: %{"tags" => [tag]}}

      for address <- [address, %{ens_domain_name: nil, metadata: %{"tags" => [tag]}}] do
        assert %{"metadata" => %{"tags" => [%{"name" => @label}, ^tag]}} = Helper.address_with_info(address, hash)
      end
    end

    test "adds nothing to an address without a label" do
      address = insert(:address)

      assert %{"metadata" => nil} = Helper.address_with_info(address, address.hash)
      assert %{"metadata" => nil} = Helper.address_with_info(nil, address.hash)
    end
  end
end
