# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.ScaledUi.TransferPairingTest do
  use ExUnit.Case, async: true

  alias Explorer.Chain.ScaledUi.TransferPairing

  describe "pair/2" do
    test "prefers the adjacent event and gives the rest out in log order" do
      transfers = [transfer(1, 5), transfer(10, 5), transfer(20, 5), transfer(30, 6)]
      ui_events = [ui_event(9, 5), ui_event(11, 5), ui_event(13, 5), ui_event(40, 7)]

      assert {matches, 1} = TransferPairing.pair(transfers, ui_events)

      assert matches == %{
               key(1) => Decimal.new(1011),
               key(10) => Decimal.new(1009),
               key(20) => Decimal.new(1013)
             }
    end

    test "compares amounts exactly and addresses without regard to case" do
      amount = Integer.pow(2, 255)

      transfers = [transfer(1, amount), %{transfer(5, amount) | from_address_hash: address("AB")}]
      ui_events = [ui_event(2, amount + 1), %{ui_event(6, amount) | from_address_hash: address("ab")}]

      assert {matches, 1} = TransferPairing.pair(transfers, ui_events)
      assert matches == %{key(5) => Decimal.new(1006)}
    end

    test "leaves a transfer without an amount unmatched" do
      transfers = [%{transfer(1, 5) | amount: nil}, transfer(4, 5)]

      assert TransferPairing.pair(transfers, [ui_event(2, 5)]) == {%{key(4) => Decimal.new(1002)}, 0}
    end

    @tag timeout: 10_000
    test "handles thousands of transfers and events that do not match in one transaction" do
      transfers = for index <- 1..3_000, do: transfer(index, 1)
      ui_events = for index <- 5_001..8_000, do: ui_event(index, 2)

      assert TransferPairing.pair(transfers, ui_events) == {%{}, 3_000}
    end
  end

  defp transfer(log_index, amount) do
    %{
      amount: Decimal.new(amount),
      block_hash: hash("b1"),
      transaction_hash: hash("a1"),
      token_contract_address_hash: address("c1"),
      from_address_hash: address("f1"),
      to_address_hash: address("e1"),
      log_index: log_index
    }
  end

  defp ui_event(log_index, amount),
    do: log_index |> transfer(amount) |> Map.put(:ui_value, Decimal.new(1000 + log_index))

  defp key(log_index), do: {hash("b1"), hash("a1"), log_index}

  defp hash(byte), do: "0x" <> String.duplicate(byte, 32)
  defp address(byte), do: "0x" <> String.duplicate(byte, 20)
end
