defmodule Badger.TxBuilder do
  @moduledoc """
  Constructs unsigned BTC transactions for payouts and refunds.

  Handles UTXO selection from the pool wallet, fee estimation via
  `estimatesmartfee`, and raw transaction construction via `createrawtransaction`.
  Signing is delegated to the calling application — this module produces only
  unsigned transaction data.
  """

  require Logger

  alias Core.Precision

  # INVARIANT: Outputs below this value are uneconomical to spend.
  @dust_threshold_sats 546

  # Taproot key-path spend vsize estimates.
  @vbytes_overhead 10.5
  @vbytes_per_input 58
  @vbytes_per_output 43

  # --- Public API ---

  @doc "Build an unsigned payout transaction."
  @spec build_payout(
          recipient_address :: String.t(),
          amount_sats :: pos_integer(),
          fee_rate :: number() | nil
        ) :: {:ok, hex :: String.t()} | {:error, term()}
  def build_payout(recipient_address, amount_sats, fee_rate \\ nil) do
    build_transaction(recipient_address, amount_sats, fee_rate)
  end

  @doc "Build an unsigned refund transaction."
  @spec build_refund(
          refund_address :: String.t(),
          amount_sats :: pos_integer(),
          fee_rate :: number() | nil
        ) :: {:ok, hex :: String.t()} | {:error, term()}
  def build_refund(refund_address, amount_sats, fee_rate \\ nil) do
    build_transaction(refund_address, amount_sats, fee_rate)
  end

  # --- Private Helpers ---

  defp build_transaction(address, amount_sats, fee_rate)
       when is_binary(address) and byte_size(address) > 0 and
              is_integer(amount_sats) and amount_sats > 0 do
    with {:ok, rate} when rate > 0 <- resolve_fee_rate(fee_rate),
         {:ok, utxos} <- client().listunspent(),
         {:ok, selected, total_input} <- select_utxos(utxos, amount_sats, rate),
         {:ok, outputs} <-
           build_outputs(address, amount_sats, total_input, rate, length(selected)) do
      inputs =
        Enum.map(selected, fn utxo ->
          %{"txid" => utxo["txid"], "vout" => utxo["vout"]}
        end)

      client().createrawtransaction(inputs, outputs)
    end
  end

  defp build_transaction(_, _, _), do: {:error, :invalid_params}

  defp resolve_fee_rate(nil) do
    fallback = Application.get_env(:badger, :fallback_fee_rate, 5)

    case client().estimatesmartfee(6) do
      {:ok, rate} ->
        {:ok, rate}

      {:error, reason} ->
        Logger.warning(
          "TxBuilder: fee estimation failed (#{inspect(reason)}), using fallback #{fallback} sat/vB"
        )

        {:ok, fallback}
    end
  end

  defp resolve_fee_rate(rate) when is_number(rate), do: {:ok, rate}

  defp select_utxos(utxos, amount_sats, fee_rate) do
    # Sort UTXOs by value descending for greedy selection.
    sorted =
      utxos
      |> Enum.filter(fn u -> u["confirmations"] > 0 end)
      |> Enum.sort_by(fn u -> u["amount"] end, :desc)

    do_select(sorted, amount_sats, fee_rate, [], 0)
  end

  defp do_select([], _target, _rate, _selected, _total) do
    {:error, :insufficient_funds}
  end

  defp do_select([utxo | rest], target, rate, selected, total) do
    utxo_sats = btc_to_sats(utxo["amount"])
    new_total = total + utxo_sats
    new_selected = [utxo | selected]
    num_inputs = length(new_selected)

    # Estimate fee with 1 output (no change) or 2 outputs (with change).
    fee_no_change = estimate_fee(num_inputs, 1, rate)
    fee_with_change = estimate_fee(num_inputs, 2, rate)

    cond do
      # Exact match or slightly over — no change needed.
      new_total >= target + fee_no_change and
          new_total - target - fee_no_change < @dust_threshold_sats ->
        {:ok, new_selected, new_total}

      # Enough for amount + fee + change.
      new_total >= target + fee_with_change + @dust_threshold_sats ->
        {:ok, new_selected, new_total}

      true ->
        do_select(rest, target, rate, new_selected, new_total)
    end
  end

  defp build_outputs(address, amount_sats, total_input, fee_rate, num_inputs) do
    fee_one = estimate_fee(num_inputs, 1, fee_rate)
    fee_two = estimate_fee(num_inputs, 2, fee_rate)

    change = total_input - amount_sats - fee_two
    amount_btc = sats_to_btc_number(amount_sats)

    if change >= @dust_threshold_sats do
      case pool_change_address() do
        {:ok, change_address} ->
          change_btc = sats_to_btc_number(change)
          {:ok, [%{address => amount_btc}, %{change_address => change_btc}]}

        error ->
          error
      end
    else
      # No change output — absorb remainder into fee.
      remaining = total_input - amount_sats

      if remaining >= fee_one do
        {:ok, [%{address => amount_btc}]}
      else
        {:error, :insufficient_funds}
      end
    end
  end

  defp estimate_fee(num_inputs, num_outputs, sat_per_vbyte) do
    vsize = @vbytes_overhead + num_inputs * @vbytes_per_input + num_outputs * @vbytes_per_output
    ceil(vsize * sat_per_vbyte)
  end

  defp btc_to_sats(btc) when is_number(btc) do
    btc |> Precision.btc_to_sats() |> Decimal.to_integer()
  end

  # Converts integer sats to a BTC number for Bitcoin Core JSON-RPC.
  # Uses Decimal internally for precision, then converts to float at the boundary
  # because createrawtransaction expects numeric (not string) values in JSON.
  # Safe for BTC amounts: IEEE 754 can represent all 8-decimal BTC values exactly
  # up to ~0.04 BTC, and rounds correctly for larger practical amounts.
  defp sats_to_btc_number(sats) when is_integer(sats) do
    sats |> Precision.sats() |> Precision.sats_to_btc() |> Decimal.to_float()
  end

  defp pool_change_address do
    case Application.get_env(:badger, :pool_change_address) do
      nil -> {:error, :no_change_address}
      addr when is_binary(addr) and byte_size(addr) > 0 -> {:ok, addr}
      _ -> {:error, :invalid_change_address}
    end
  end

  defp client do
    Application.get_env(:badger, :client, Badger.Client)
  end
end
