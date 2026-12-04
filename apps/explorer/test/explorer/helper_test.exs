# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.HelperTest do
  use ExUnit.Case
  alias Explorer.Helper
  alias Explorer.Chain.Data

  describe "parse_decimal/1" do
    test "parses ordinary and uint256-sized values" do
      uint256_max = "115792089237316195423570985008687907853269984665640564039457584007913129639935"

      assert Helper.parse_decimal("2.99") == {Decimal.new("2.99"), ""}
      assert Helper.parse_decimal("1.23E-7") == {Decimal.new("1.23E-7"), ""}
      assert Helper.parse_decimal(uint256_max) == {Decimal.new(uint256_max), ""}
      assert Helper.parse_decimal("1.5abc") == {Decimal.new("1.5"), "abc"}
      assert Helper.parse_decimal("abc") == :error
    end

    test "rejects an exponent beyond 1000 in absolute value" do
      assert Helper.parse_decimal("1e1000") == {Decimal.new("1e1000"), ""}
      assert Helper.parse_decimal("1e1001") == :error
      assert Helper.parse_decimal("1e1000000") == :error
      assert Helper.parse_decimal("-1e-1000000") == :error
    end
  end

  describe "decode_data/2" do
    test "decodes 0x starting bytes" do
      data = "0x3078f11400000000000000000000000000000000000000000000000000000000"
      types = [{:uint, 32}]

      assert [21_924_702_239_838_702_630_355_123_058_721_243_447_914_074_382_437_861_546_344_133_536_048_966_795_264] ==
               Helper.decode_data(data, types)
    end

    test "decodes 0x starting bytes with %Data{} struct" do
      data = %Data{
        bytes: <<48, 120, 241, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0>>
      }

      types = [{:uint, 32}]

      assert [21_924_702_239_838_702_630_355_123_058_721_243_447_914_074_382_437_861_546_344_133_536_048_966_795_264] ==
               Helper.decode_data(data, types)
    end
  end
end
