defmodule Badger.PollerTest do
  use ExUnit.Case, async: false

  alias Badger.MockClient
  alias Badger.Poller
  alias Badger.Poller.Dispatcher

  setup do
    MockClient.ensure_table()
    MockClient.clear_responses()
    :ok
  end

  defp start_poller(extra_opts \\ []) do
    test_pid = self()

    defaults = [
      lookup_address: fn
        "bc1p_watched" -> {:ok, "swap_123"}
        _ -> :not_found
      end,
      on_deposit: fn info -> send(test_pid, {:deposit, info}) end,
      on_confirmation: fn info -> send(test_pid, {:confirmation, info}) end,
      on_confirmed: fn info -> send(test_pid, {:confirmed, info}) end,
      on_unconfirmed: fn info -> send(test_pid, {:unconfirmed, info}) end,
      on_reorg: fn info -> send(test_pid, {:reorg, info}) end,
      on_balance: fn info -> send(test_pid, {:balance, info}) end,
      on_health: fn info -> send(test_pid, {:health, info}) end,
      # Start with a known block hash so the first poll doesn't just checkpoint.
      last_block_hash: "00000000000000000001abc123",
      # Long intervals — tests trigger cycles manually.
      poll_interval_ms: 60_000,
      balance_interval_ms: 60_000,
      health_interval_ms: 60_000,
      name: :"poller_#{System.unique_integer([:positive])}"
    ]

    opts = Keyword.merge(defaults, extra_opts)
    start_supervised!({Poller, opts})
  end

  defp trigger_poll(pid) do
    send(pid, :poll)
    _ = :sys.get_state(pid)
  end

  defp trigger_balance(pid) do
    send(pid, :balance)
    _ = :sys.get_state(pid)
  end

  defp trigger_health(pid) do
    send(pid, :health)
    _ = :sys.get_state(pid)
  end

  describe "deposit detection" do
    test "fires on_deposit callback for new receive transactions" do
      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "deposit_tx_1",
               "amount" => 0.001,
               "confirmations" => 1
             }
           ],
           lastblock: "block_hash_1"
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      assert_receive {:deposit, info}
      assert info.ref == "swap_123"
      assert info.txid == "deposit_tx_1"
      assert info.amount_sats == 100_000
    end

    test "ignores transactions to unwatched addresses" do
      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_unknown",
               "txid" => "tx_unknown",
               "amount" => 0.5,
               "confirmations" => 1
             }
           ],
           lastblock: "block_hash_2"
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      refute_receive {:deposit, _}, 50
    end
  end

  describe "confirmation tracking" do
    test "fires on_confirmation callback when confirmations increase" do
      # First poll: deposit appears with 1 confirmation.
      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "conf_tx_1",
               "amount" => 0.001,
               "confirmations" => 1
             }
           ],
           lastblock: "block_hash_3"
         }}
      )

      pid = start_poller()
      trigger_poll(pid)
      assert_receive {:deposit, _}

      # Second poll: same tx now has 2 confirmations.
      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "conf_tx_1",
               "amount" => 0.001,
               "confirmations" => 2
             }
           ],
           lastblock: "block_hash_3b"
         }}
      )

      trigger_poll(pid)

      assert_receive {:confirmation, info}
      assert info.confirmations == 2
    end

    test "fires on_confirmed when required confirmations reached" do
      # First poll: deposit appears with 1 confirmation.
      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "confirmed_tx_1",
               "amount" => 0.002,
               "confirmations" => 1
             }
           ],
           lastblock: "block_hash_4"
         }}
      )

      pid = start_poller(confirmations: 3)
      trigger_poll(pid)
      assert_receive {:deposit, _}

      # Second poll: tx now has 3 confirmations — meets threshold.
      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "confirmed_tx_1",
               "amount" => 0.002,
               "confirmations" => 3
             }
           ],
           lastblock: "block_hash_4b"
         }}
      )

      trigger_poll(pid)

      assert_receive {:confirmed, info}
      assert info.ref == "swap_123"
      assert info.confirmations == 3
    end
  end

  describe "reorg detection" do
    test "fires on_reorg when confirmations decrease" do
      # First poll: deposit with 5 confirmations.
      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "reorg_tx_1",
               "amount" => 0.001,
               "confirmations" => 5
             }
           ],
           lastblock: "block_hash_5"
         }}
      )

      pid = start_poller()
      trigger_poll(pid)
      assert_receive {:deposit, _}

      # Second poll: reorg drops confirmations to 2.
      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "reorg_tx_1",
               "amount" => 0.001,
               "confirmations" => 2
             }
           ],
           lastblock: "block_hash_5b"
         }}
      )

      trigger_poll(pid)

      assert_receive {:reorg, info}
      assert info.previous_confirmations == 5
      assert info.confirmations == 2
    end

    test "fires on_unconfirmed when a confirmed deposit reorgs below threshold" do
      # First poll: deposit with 1 confirmation.
      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "unconf_tx_1",
               "amount" => 0.001,
               "confirmations" => 1
             }
           ],
           lastblock: "block_hash_6"
         }}
      )

      pid = start_poller(confirmations: 3)
      trigger_poll(pid)
      assert_receive {:deposit, _}

      # Second poll: reaches 3 confirmations (confirmed).
      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "unconf_tx_1",
               "amount" => 0.001,
               "confirmations" => 3
             }
           ],
           lastblock: "block_hash_6b"
         }}
      )

      trigger_poll(pid)
      assert_receive {:confirmed, _}

      # Third poll: reorg drops to 1 — should fire on_unconfirmed.
      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "unconf_tx_1",
               "amount" => 0.001,
               "confirmations" => 1
             }
           ],
           lastblock: "block_hash_6c"
         }}
      )

      trigger_poll(pid)

      assert_receive {:reorg, _}
      assert_receive {:unconfirmed, info}
      assert info.ref == "swap_123"
      assert info.previous_confirmations == 3
      assert info.confirmations == 1
    end
  end

  describe "balance sync" do
    test "fires on_balance callback" do
      MockClient.set_response(:getbalance, {:ok, 2.5})

      pid = start_poller()
      trigger_balance(pid)

      assert_receive {:balance, info}
      assert info.total_balance == 250_000_000
    end
  end

  describe "health check" do
    test "reports healthy status" do
      MockClient.set_response(
        :getblockchaininfo,
        {:ok, %{"blocks" => 850_000, "initialblockdownload" => false}}
      )

      pid = start_poller()
      trigger_health(pid)

      assert_receive {:health, info}
      assert info.status == :healthy
      assert info.block_height == 850_000
    end

    test "reports syncing status" do
      MockClient.set_response(
        :getblockchaininfo,
        {:ok, %{"blocks" => 100_000, "initialblockdownload" => true}}
      )

      pid = start_poller()
      trigger_health(pid)

      assert_receive {:health, info}
      assert info.status == :syncing
    end

    test "reports unreachable on error" do
      MockClient.set_response(:getblockchaininfo, {:error, :connection_refused})

      pid = start_poller()
      trigger_health(pid)

      assert_receive {:health, info}
      assert info.status == :unreachable
    end
  end

  describe "RPC failure resilience" do
    test "poller continues running after listsinceblock failure" do
      MockClient.set_response(:listsinceblock, {:error, :connection_refused})

      pid = start_poller()
      trigger_poll(pid)

      assert Process.alive?(pid)
    end
  end

  describe "dispatcher ordering + bounded fan-out" do
    test "on_reorg always precedes on_unconfirmed (serialised dispatch)" do
      # Deposit appears with 1 conf, then confirms at 3, then reorgs to 1.
      pid = start_poller()

      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "order_tx",
               "amount" => 0.01,
               "confirmations" => 3
             }
           ],
           lastblock: "block_order_1"
         }}
      )

      trigger_poll(pid)
      sync_callbacks(pid)
      assert_received {:deposit, _}

      # Poll 2: confs increase to 4 — on_confirmed fires.
      MockClient.set_response(
        {:gettransaction, "order_tx"},
        {:ok, %{confirmations: 4, amount: 0.01, txid: "order_tx"}}
      )

      MockClient.set_response(
        :listsinceblock,
        {:ok, %{transactions: [], lastblock: "block_order_2"}}
      )

      trigger_poll(pid)
      sync_callbacks(pid)
      assert_received {:confirmed, _}

      # Poll 3: reorg down to 1 conf.
      MockClient.set_response(
        {:gettransaction, "order_tx"},
        {:ok, %{confirmations: 1, amount: 0.01, txid: "order_tx"}}
      )

      trigger_poll(pid)
      sync_callbacks(pid)

      # Mailbox order must be reorg BEFORE unconfirmed — the documented
      # contract, now guaranteed by the serialised dispatcher. Comparing
      # positions (not assert_received, which skips non-matches).
      msgs = flush_messages([])

      reorg_idx = Enum.find_index(msgs, &match?({:reorg, _}, &1))
      unconf_idx = Enum.find_index(msgs, &match?({:unconfirmed, _}, &1))

      assert reorg_idx != nil and unconf_idx != nil
      assert reorg_idx < unconf_idx
    end
  end

  describe "finality-depth eviction" do
    test "confirmed deposits are kept until buried past finality_depth" do
      pid = start_poller(finality_depth: 100)

      MockClient.set_response(
        :listsinceblock,
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "evict_tx",
               "amount" => 0.01,
               "confirmations" => 3
             }
           ],
           lastblock: "block_evict_1"
         }}
      )

      trigger_poll(pid)
      sync_callbacks(pid)
      assert_received {:deposit, _}

      # Poll 2: confs jump to 50 — on_confirmed fires (increase past
      # threshold); 50 < 100, so the deposit is NOT evicted.
      MockClient.set_response(
        {:gettransaction, "evict_tx"},
        {:ok, %{confirmations: 50, amount: 0.01, txid: "evict_tx"}}
      )

      MockClient.set_response(
        :listsinceblock,
        {:ok, %{transactions: [], lastblock: "block_evict_2"}}
      )

      trigger_poll(pid)
      assert map_size(:sys.get_state(pid).deposits) == 1

      # At 100 confs: buried — evicted.
      MockClient.set_response(
        {:gettransaction, "evict_tx"},
        {:ok, %{confirmations: 100, amount: 0.01, txid: "evict_tx"}}
      )

      trigger_poll(pid)
      assert map_size(:sys.get_state(pid).deposits) == 0
    end
  end

  describe "first-poll anchoring" do
    test "no-checkpoint boot anchors one block deep so tip-block deposits are seen" do
      # The deposit lives in the TIP block. listsinceblock keyed on the
      # PREVIOUS block returns it; keyed on the tip it would not.
      MockClient.set_response(
        :getblockchaininfo,
        {:ok,
         %{
           "blocks" => 850_000,
           "bestblockhash" => "tip_hash",
           "initialblockdownload" => false
         }}
      )

      MockClient.set_response(
        {:getblockheader, "tip_hash"},
        {:ok, %{previous_block_hash: "prev_hash"}}
      )

      MockClient.set_response(
        {:listsinceblock, "prev_hash"},
        {:ok,
         %{
           transactions: [
             %{
               "category" => "receive",
               "address" => "bc1p_watched",
               "txid" => "tip_block_tx",
               "amount" => 0.02,
               "confirmations" => 1
             }
           ],
           lastblock: "tip_hash"
         }}
      )

      # No last_block_hash — fresh boot path. First poll anchors one
      # block deep; second poll fetches since the PREVIOUS block.
      pid = start_poller(last_block_hash: nil)
      trigger_poll(pid)
      trigger_poll(pid)
      sync_callbacks(pid)

      assert_received {:deposit, info}
      assert info.txid == "tip_block_tx"
    end
  end

  defp sync_callbacks(pid) do
    pid |> :sys.get_state() |> Map.fetch!(:dispatcher) |> Dispatcher.sync()
  end

  defp flush_messages(acc) do
    receive do
      msg -> flush_messages([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
