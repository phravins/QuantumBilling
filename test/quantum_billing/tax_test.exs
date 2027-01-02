defmodule QuantumBilling.TaxTest do
  use ExUnit.Case, async: true

  alias QuantumBilling.Tax

  describe "percent/1" do
    test "formats positive and zero basis points without trailing zeros" do
      assert Tax.percent(0) == "0"
      assert Tax.percent(500) == "5"
      assert Tax.percent(750) == "7.5"
      assert Tax.percent(705) == "7.05"
      assert Tax.percent(2000) == "20"
    end

    test "formats negative basis points cleanly without misplacing the sign" do
      assert Tax.percent(-500) == "-5"
      assert Tax.percent(-750) == "-7.5"
      assert Tax.percent(-50) == "-0.5"
      assert Tax.percent(-5) == "-0.05"
    end

    test "falls back to 0 for non-integers" do
      assert Tax.percent(nil) == "0"
    end
  end
end
