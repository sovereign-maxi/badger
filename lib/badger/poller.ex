defmodule Badger.Poller do
  @moduledoc """
  Watches Bitcoin Core for deposits, confirmations, and health status.

  Polls `listsinceblock` for new deposits, tracks confirmation counts,
  syncs wallet balance, and monitors node health. All state changes
  are reported via callbacks.

  ## Options

  - `:lookup_address` — `fn address -> {:ok, ref} | :not_found end` (required)
  - `:on_deposit` — callback for new deposits
  - `:on_confirmation` — callback for confirmation updates
  - `:on_confirmed` — callback when required confirmations reached
  - `:on_unconfirmed` — callback when a previously-confirmed deposit drops below threshold.
    Only fires for deposits where `on_confirmed` already fired. Always preceded by `on_reorg`.
  - `:on_reorg` — callback for any confirmation count decrease (all reorgs)
  - `:on_balance` — callback for balance changes
  - `:on_health` — callback for health status changes
  - `:confirmations` — required confirmation count (default: 3)
  - `:poll_interval_ms` — deposit poll interval (default: 10_000)
  - `:balance_interval_ms` — balance sync interval (default: 30_000)
  - `:health_interval_ms` — health check interval (default: 60_000)
  - `:max_tracked` — maximum tracked deposits (default: 10_000)
  - `:last_block_hash` — resume from a known block hash (default: nil)
  - `:finality_depth` — evict confirmed deposits only once buried this
    many blocks (default: 100). Eviction by depth, not time, so a reorg
    of a *credited* deposit can always still fire `on_unconfirmed`.
  - `:name` — GenServer name (default: __MODULE__)

  ## Delivery contract (read this before writing consumers)

  Callbacks are **at-least-once**: after a restart, `on_deposit` /
  `on_confirmed` re-fire for transactions still inside the
  `listsinceblock` window. Consumers MUST dedupe by `txid` (a seen-set
  or a WAL dedup entry) — credit decisions keyed on these callbacks
  have to be idempotent.

  Callbacks run on a single serialised `Dispatcher` process: in
  emission order, one at a time, never concurrently. Ordering
  guarantees in the table above (e.g. `on_reorg` before
  `on_unconfirmed`) hold by construction. A deposit flood produces a
  queue on the dispatcher, not a task storm into the consumer.
  """

  use GenServer

  require Logger

  alias Badger.Poller.Dispatcher
  alias Core.Precision

  @default_poll_ms 10_000
  @default_balance_ms 30_000
  @default_health_ms 60_000
  @default_confirmations 3
  @default_max_tracked 10_000

  # Confirmed deposits are evicted once buried this many blocks. Depth,
  # not time: a reversal of a credited deposit must always still be
  # able to fire `on_unconfirmed`. 100 blocks ≈ ~16 hours of finality.
  @default_finality_depth 100

  # --- Public API ---

  @doc "Start the poller. See module docs for options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  # --- GenServer Callbacks ---

  @impl GenServer
  def init(opts) do
    poll_ms = Keyword.get(opts, :poll_interval_ms, @default_poll_ms)
    balance_ms = Keyword.get(opts, :balance_interval_ms, @default_balance_ms)
    health_ms = Keyword.get(opts, :health_interval_ms, @default_health_ms)
    max_tracked = Keyword.get(opts, :max_tracked, @default_max_tracked)

    # Serialised callback dispatch — see `Badger.Poller.Dispatcher`.
    # Linked: if either dies, both restart together under the consumer's
    # supervisor, keeping ordering and state consistent.
    {:ok, dispatcher} = Dispatcher.start_link()

    state = %{
      last_block_hash: Keyword.get(opts, :last_block_hash),
      poll_ms: poll_ms,
      balance_ms: balance_ms,
      health_ms: health_ms,
      confirmations: Keyword.get(opts, :confirmations, @default_confirmations),
      max_tracked: max_tracked,
      finality_depth: Keyword.get(opts, :finality_depth, @default_finality_depth),
      dispatcher: dispatcher,
      lookup_address: Keyword.fetch!(opts, :lookup_address),
      on_deposit: Keyword.get(opts, :on_deposit),
      on_confirmation: Keyword.get(opts, :on_confirmation),
      on_confirmed: Keyword.get(opts, :on_confirmed),
      on_unconfirmed: Keyword.get(opts, :on_unconfirmed),
      on_reorg: Keyword.get(opts, :on_reorg),
      on_balance: Keyword.get(opts, :on_balance),
      on_health: Keyword.get(opts, :on_health),
      deposits: %{},
      last_balance: nil
    }

    schedule(:poll, poll_ms)
    schedule(:balance, balance_ms)
    schedule(:health, health_ms)

    {:ok, state}
  end

  @impl GenServer
  def handle_info(:poll, state) do
    {polled, seen_txids} = do_poll(state)
    updated = check_confirmations(polled, seen_txids)
    evicted = evict_confirmed(updated)
    schedule(:poll, evicted.poll_ms)
    {:noreply, evicted}
  end

  @impl GenServer
  def handle_info(:balance, state) do
    updated = sync_balance(state)
    schedule(:balance, updated.balance_ms)
    {:noreply, updated}
  end

  @impl GenServer
  def handle_info(:health, state) do
    check_health(state)
    schedule(:health, state.health_ms)
    {:noreply, state}
  end

  # Catch-all for unexpected messages.
  @impl GenServer
  def handle_info(_, state) do
    {:noreply, state}
  end

  # --- Deposit Detection ---

  defp do_poll(%{last_block_hash: nil} = state) do
    # First poll with no checkpoint — anchor one block DEEPER than the
    # tip. `listsinceblock(hash)` is exclusive of `hash`'s own block, so
    # anchoring at the tip would skip any deposit that confirmed inside
    # the tip block during the boot window.
    case client().getblockchaininfo() do
      {:ok, %{"bestblockhash" => hash}} when is_binary(hash) ->
        checkpoint =
          case client().getblockheader(hash) do
            {:ok, %{previous_block_hash: prev}} when is_binary(prev) -> prev
            _ -> hash
          end

        Logger.info(
          "Poller: no checkpoint, anchoring one block deep at #{String.slice(checkpoint, 0, 12)}..."
        )

        {%{state | last_block_hash: checkpoint}, MapSet.new()}

      {:error, reason} ->
        Logger.warning("Poller: getblockchaininfo failed on first poll: #{inspect(reason)}")
        {state, MapSet.new()}
    end
  end

  defp do_poll(state) do
    case client().listsinceblock(state.last_block_hash) do
      {:ok, %{transactions: txs, lastblock: lastblock}} ->
        {processed, seen_txids} = process_transactions(txs, state)
        {%{processed | last_block_hash: lastblock}, seen_txids}

      {:error, {:rpc_error, _} = reason} ->
        # RPC error likely means bad block hash — reset to current tip.
        Logger.warning(
          "Poller: listsinceblock RPC error (#{inspect(reason)}), resetting to current tip"
        )

        {%{state | last_block_hash: nil}, MapSet.new()}

      {:error, reason} ->
        Logger.warning("Poller: listsinceblock failed: #{inspect(reason)}")
        {state, MapSet.new()}
    end
  end

  defp process_transactions(txs, state) do
    receives = Enum.filter(txs, fn tx -> tx["category"] == "receive" end)
    seen_txids = receives |> Enum.map(& &1["txid"]) |> Enum.reject(&is_nil/1) |> MapSet.new()

    # First, record any new deposits.
    with_new = Enum.reduce(receives, state, &maybe_record_deposit/2)

    # Then, update confirmations for known deposits from the same listsinceblock data.
    # This avoids individual gettransaction calls for deposits that appear in the response.
    updated = update_confirmations_from_txs(receives, with_new)

    {updated, seen_txids}
  end

  defp update_confirmations_from_txs(txs, state) do
    required = state.confirmations

    Enum.reduce(txs, state, fn tx, acc ->
      txid = tx["txid"]
      new_confs = tx["confirmations"] || 0

      case Map.get(acc.deposits, txid) do
        nil -> acc
        deposit -> update_confirmation(txid, deposit, new_confs, required, acc)
      end
    end)
  end

  defp maybe_record_deposit(tx, state) do
    address = tx["address"]
    txid = tx["txid"]

    cond do
      # Skip transactions with missing txid or address.
      is_nil(txid) or is_nil(address) ->
        state

      # Skip already-tracked.
      Map.has_key?(state.deposits, txid) ->
        state

      # At capacity — log warning so operators know deposits are being missed.
      map_size(state.deposits) >= state.max_tracked ->
        Logger.warning(
          "Poller: max_tracked (#{state.max_tracked}) reached, dropping deposit #{txid}"
        )

        state

      true ->
        case safe_lookup(state.lookup_address, address) do
          {:ok, ref} -> record_deposit(tx, ref, address, state)
          _ -> state
        end
    end
  end

  defp record_deposit(tx, ref, address, state) do
    txid = tx["txid"]
    amount_sats = (tx["amount"] || 0) |> Precision.btc_to_sats() |> Decimal.to_integer()
    confirmations = tx["confirmations"] || 0

    deposit = %{
      ref: ref,
      confirmations: confirmations,
      address: address,
      amount_sats: amount_sats,
      reached: false
    }

    invoke(state, state.on_deposit, %{
      ref: ref,
      txid: txid,
      address: address,
      amount_sats: amount_sats,
      confirmations: confirmations
    })

    %{state | deposits: Map.put(state.deposits, txid, deposit)}
  end

  # Wrap the lookup callback so a crash doesn't take down the poller.
  defp safe_lookup(callback, address) do
    callback.(address)
  catch
    kind, reason ->
      Logger.error("Poller: lookup_address callback failed (#{kind}): #{inspect(reason)}")
      :not_found
  end

  # --- Confirmation Tracking ---

  defp check_confirmations(state, seen_txids) do
    required = state.confirmations

    Enum.reduce(state.deposits, state, fn {txid, deposit}, acc ->
      # Skip deposits already updated from listsinceblock data this cycle.
      if MapSet.member?(seen_txids, txid) do
        acc
      else
        check_single_deposit(txid, deposit, required, acc)
      end
    end)
  end

  defp check_single_deposit(txid, deposit, required, state) do
    case client().gettransaction(txid) do
      {:ok, %{confirmations: new_confs}} ->
        update_confirmation(txid, deposit, new_confs, required, state)

      {:error, reason} ->
        Logger.warning("Poller: gettransaction failed for #{txid}: #{inspect(reason)}")
        state
    end
  end

  defp update_confirmation(txid, deposit, new_confs, required, state) do
    prev_confs = deposit.confirmations

    cond do
      new_confs > prev_confs ->
        handle_confirmation_increase(txid, deposit, new_confs, required, state)

      new_confs < prev_confs ->
        handle_reorg(txid, deposit, new_confs, prev_confs, state)

      true ->
        state
    end
  end

  defp handle_confirmation_increase(txid, deposit, new_confs, required, state) do
    with_confs = %{deposit | confirmations: new_confs}

    invoke(state, state.on_confirmation, %{
      ref: deposit.ref,
      txid: txid,
      confirmations: new_confs,
      required: required
    })

    final =
      if new_confs >= required and not deposit.reached do
        invoke(state, state.on_confirmed, %{
          ref: deposit.ref,
          txid: txid,
          confirmations: new_confs,
          required: required
        })

        %{with_confs | reached: true}
      else
        with_confs
      end

    %{state | deposits: Map.put(state.deposits, txid, final)}
  end

  defp handle_reorg(txid, deposit, new_confs, prev_confs, state) do
    updated = %{deposit | confirmations: new_confs, reached: false}

    invoke(state, state.on_reorg, %{
      ref: deposit.ref,
      txid: txid,
      previous_confirmations: prev_confs,
      confirmations: new_confs
    })

    # Alert the consuming app that a previously-confirmed deposit is no longer confirmed.
    if deposit.reached do
      invoke(state, state.on_unconfirmed, %{
        ref: deposit.ref,
        txid: txid,
        previous_confirmations: prev_confs,
        confirmations: new_confs,
        required: state.confirmations
      })
    end

    %{state | deposits: Map.put(state.deposits, txid, updated)}
  end

  # --- Eviction ---

  defp evict_confirmed(%{deposits: deposits} = state) when map_size(deposits) == 0, do: state

  defp evict_confirmed(state) do
    # Evict only deposits buried under `finality_depth` blocks. Time- or
    # cycle-based eviction would let a deep reorg silently reverse a
    # credited deposit — the exact failure `on_unconfirmed` exists to
    # report. Depth-based eviction keeps the reversal-reporting window
    # open for the entire economically-relevant reorg horizon.
    {evict_entries, keep_deposits} =
      Enum.split_with(state.deposits, fn {_, deposit} ->
        deposit.reached and deposit.confirmations >= state.finality_depth
      end)

    if evict_entries != [] do
      %{state | deposits: Map.new(keep_deposits)}
    else
      state
    end
  end

  # --- Balance Sync ---

  defp sync_balance(state) do
    case client().getbalance() do
      {:ok, btc_balance} ->
        balance_sats = btc_balance |> Precision.btc_to_sats() |> Decimal.to_integer()

        if balance_sats != state.last_balance do
          invoke(state, state.on_balance, %{
            total_balance: balance_sats,
            previous_balance: state.last_balance
          })
        end

        %{state | last_balance: balance_sats}

      {:error, reason} ->
        Logger.warning("Poller: balance sync failed: #{inspect(reason)}")
        state
    end
  end

  # --- Health Check ---

  defp check_health(state) do
    case client().getblockchaininfo() do
      {:ok, %{"blocks" => height, "initialblockdownload" => false}} when is_integer(height) ->
        invoke(state, state.on_health, %{status: :healthy, block_height: height})

      {:ok, %{"initialblockdownload" => false}} ->
        invoke(state, state.on_health, %{status: :healthy, block_height: nil})

      {:ok, %{"initialblockdownload" => true}} ->
        invoke(state, state.on_health, %{status: :syncing, block_height: nil})

      {:ok, _} ->
        invoke(state, state.on_health, %{status: :unknown, block_height: nil})

      {:error, _} ->
        invoke(state, state.on_health, %{status: :unreachable, block_height: nil})
    end
  end

  # --- Helpers ---

  defp invoke(_state, nil, _), do: :ok

  # Dispatch through the serialised Dispatcher — bounded fan-out, strict
  # emission ordering. See `Badger.Poller.Dispatcher`.
  defp invoke(state, callback, payload) do
    Dispatcher.dispatch(state.dispatcher, callback, payload)
  end

  defp client do
    Application.get_env(:badger, :client, Badger.Client)
  end

  defp schedule(msg, ms) do
    Process.send_after(self(), msg, ms)
  end
end
