defmodule Badger.TxBuilderTest do
  use ExUnit.Case, async: false

  alias Badger.MockClient
  alias Badger.TxBuilder

  setup do
    MockClient.ensure_table()
    MockClient.clear_responses()
    :ok
  end

  describe "build_payout/3" do
    test "builds a transaction with sufficient funds" do
      MockClient.set_response(
        :listunspent,
        {:ok,
         [
           %{
             "txid" => "tx1",
             "vout" => 0,
             "amount" => 0.5,
             "confirmations" => 10,
             "address" => "bc1p_pool"
           }
         ]}
      )

      MockClient.set_response(:estimatesmartfee, {:ok, 5.0})
      MockClient.set_response(:createrawtransaction, {:ok, "0200000001..."})

      assert {:ok, "0200000001..."} =
               TxBuilder.build_payout("bc1p_recipient", 10_000)
    end

    test "returns error with insufficient funds" do
      MockClient.set_response(
        :listunspent,
        {:ok,
         [
           %{
             "txid" => "tx1",
             "vout" => 0,
             "amount" => 0.00001,
             "confirmations" => 10,
             "address" => "bc1p_pool"
           }
         ]}
      )

      MockClient.set_response(:estimatesmartfee, {:ok, 5.0})

      assert {:error, :insufficient_funds} =
               TxBuilder.build_payout("bc1p_recipient", 50_000_000)
    end

    test "skips unconfirmed UTXOs" do
      MockClient.set_response(
        :listunspent,
        {:ok,
         [
           %{
             "txid" => "unconfirmed_tx",
             "vout" => 0,
             "amount" => 1.0,
             "confirmations" => 0,
             "address" => "bc1p_pool"
           }
         ]}
      )

      MockClient.set_response(:estimatesmartfee, {:ok, 5.0})

      assert {:error, :insufficient_funds} =
               TxBuilder.build_payout("bc1p_recipient", 10_000)
    end

    test "uses multiple inputs when needed (greedy selection)" do
      MockClient.set_response(
        :listunspent,
        {:ok,
         [
           %{
             "txid" => "tx1",
             "vout" => 0,
             "amount" => 0.001,
             "confirmations" => 5,
             "address" => "bc1p_pool"
           },
           %{
             "txid" => "tx2",
             "vout" => 1,
             "amount" => 0.001,
             "confirmations" => 3,
             "address" => "bc1p_pool"
           }
         ]}
      )

      MockClient.set_response(:estimatesmartfee, {:ok, 1.0})
      MockClient.set_response(:createrawtransaction, {:ok, "0200000002..."})

      # 150_000 sats needs both UTXOs (100_000 each)
      assert {:ok, "0200000002..."} =
               TxBuilder.build_payout("bc1p_recipient", 150_000)
    end

    test "accepts explicit fee rate" do
      MockClient.set_response(
        :listunspent,
        {:ok,
         [
           %{
             "txid" => "tx1",
             "vout" => 0,
             "amount" => 0.5,
             "confirmations" => 10,
             "address" => "bc1p_pool"
           }
         ]}
      )

      MockClient.set_response(:createrawtransaction, {:ok, "02000000..."})

      assert {:ok, _hex} = TxBuilder.build_payout("bc1p_recipient", 10_000, 10.0)
    end
  end

  describe "build_refund/3" do
    test "builds a refund transaction" do
      MockClient.set_response(
        :listunspent,
        {:ok,
         [
           %{
             "txid" => "tx1",
             "vout" => 0,
             "amount" => 0.5,
             "confirmations" => 10,
             "address" => "bc1p_pool"
           }
         ]}
      )

      MockClient.set_response(:estimatesmartfee, {:ok, 5.0})
      MockClient.set_response(:createrawtransaction, {:ok, "0200refund..."})

      assert {:ok, "0200refund..."} =
               TxBuilder.build_refund("bc1p_refund_addr", 10_000)
    end
  end

  describe "fee calculation" do
    test "falls back to default fee rate when estimation fails" do
      MockClient.set_response(
        :listunspent,
        {:ok,
         [
           %{
             "txid" => "tx1",
             "vout" => 0,
             "amount" => 0.5,
             "confirmations" => 10,
             "address" => "bc1p_pool"
           }
         ]}
      )

      MockClient.set_response(:estimatesmartfee, {:error, {:fee_estimation_failed, ["err"]}})
      MockClient.set_response(:createrawtransaction, {:ok, "0200fallback..."})

      # Should still succeed using fallback rate
      assert {:ok, _hex} = TxBuilder.build_payout("bc1p_recipient", 10_000)
    end
  end

  describe "change output logic" do
    test "no change output when remainder is below dust threshold" do
      # With a single small UTXO that barely covers amount + fee,
      # the change should be absorbed into fee (no change output).
      MockClient.set_response(
        :listunspent,
        {:ok,
         [
           %{
             "txid" => "tx1",
             "vout" => 0,
             "amount" => 0.00011,
             "confirmations" => 10,
             "address" => "bc1p_pool"
           }
         ]}
      )

      MockClient.set_response(:estimatesmartfee, {:ok, 1.0})
      MockClient.set_response(:createrawtransaction, {:ok, "0200nodust..."})

      assert {:ok, _hex} = TxBuilder.build_payout("bc1p_recipient", 10_000)
    end

    test "dust-gap band builds instead of erroring :insufficient_funds" do
      # Regression: at 1 sat/vB, 1 input → fee_no_change=112,
      # fee_with_change=155. A UTXO of 10_680 sats for a 10_000 target
      # leaves 680: >= dust, but NOT enough to fund a change output at
      # dust (would need 10_701). Pre-fix this fell through selection
      # and returned :insufficient_funds despite a valid absorb-into-fee
      # construction (bounded overpay <= dust + one output's fee).
      MockClient.set_response(
        :listunspent,
        {:ok,
         [
           %{
             "txid" => "tx_gap",
             "vout" => 0,
             "amount" => 0.00010680,
             "confirmations" => 10,
             "address" => "bc1p_pool"
           }
         ]}
      )

      MockClient.set_response(:estimatesmartfee, {:ok, 1.0})
      MockClient.set_response(:createrawtransaction, {:ok, "0200gap..."})

      assert {:ok, "0200gap..."} = TxBuilder.build_payout("bc1p_recipient", 10_000)
    end

    test "still refuses when funds genuinely don't cover amount + fee" do
      MockClient.set_response(
        :listunspent,
        {:ok,
         [
           %{
             "txid" => "tx_short",
             "vout" => 0,
             "amount" => 0.00010050,
             "confirmations" => 10,
             "address" => "bc1p_pool"
           }
         ]}
      )

      MockClient.set_response(:estimatesmartfee, {:ok, 1.0})

      # 10_050 sats < 10_000 + 112 fee — truly insufficient.
      assert {:error, :insufficient_funds} = TxBuilder.build_payout("bc1p_recipient", 10_000)
    end
  end
end
