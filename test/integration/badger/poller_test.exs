defmodule Badger.PollerTest do
  use ExUnit.Case, async: false

  alias Badger.MockClient
  alias Badger.Poller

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
end
