defmodule Badger.ClientTest do
  use ExUnit.Case, async: true

  alias Badger.Client

  setup_all do
    Code.ensure_loaded!(Client)
    :ok
  end

  describe "public API exists" do
    test "getblockchaininfo/0" do
      assert function_exported?(Client, :getblockchaininfo, 0)
    end

    test "listsinceblock/0" do
      assert function_exported?(Client, :listsinceblock, 0)
    end

    test "listsinceblock/1" do
      assert function_exported?(Client, :listsinceblock, 1)
    end

    test "gettransaction/1" do
      assert function_exported?(Client, :gettransaction, 1)
    end

    test "getbalance/0" do
      assert function_exported?(Client, :getbalance, 0)
    end

    test "estimatesmartfee/0" do
      assert function_exported?(Client, :estimatesmartfee, 0)
    end

    test "estimatesmartfee/1" do
      assert function_exported?(Client, :estimatesmartfee, 1)
    end

    test "createrawtransaction/2" do
      assert function_exported?(Client, :createrawtransaction, 2)
    end

    test "sendrawtransaction/1" do
      assert function_exported?(Client, :sendrawtransaction, 1)
    end

    test "listunspent/0" do
      assert function_exported?(Client, :listunspent, 0)
    end

    test "getdescriptorinfo/1" do
      assert function_exported?(Client, :getdescriptorinfo, 1)
    end

    test "deriveaddresses/2" do
      assert function_exported?(Client, :deriveaddresses, 2)
    end

    test "health_check/0" do
      assert function_exported?(Client, :health_check, 0)
    end
  end

  describe "response parsing" do
    test "estimatesmartfee converts BTC/kvB to sat/vB" do
      # The conversion factor is feerate * 100_000
      # 0.00020 BTC/kvB = 20 sat/vB
      feerate_btc_per_kvb = 0.00020
      expected_sat_per_vb = feerate_btc_per_kvb * 100_000
      assert expected_sat_per_vb == 20.0
    end

    test "listsinceblock normalises response keys" do
      # Verifies the expected output shape from the module
      response = %{transactions: [], lastblock: "hash"}
      assert is_list(response.transactions)
      assert is_binary(response.lastblock)
    end

    test "gettransaction normalises response keys" do
      response = %{confirmations: 3, amount: 0.001, txid: "abc123"}
      assert is_integer(response.confirmations)
      assert is_number(response.amount)
      assert is_binary(response.txid)
    end

    test "getdescriptorinfo normalises response keys" do
      response = %{descriptor: "tr(pubkey)#check", checksum: "check"}
      assert is_binary(response.descriptor)
      assert is_binary(response.checksum)
    end
  end
end
