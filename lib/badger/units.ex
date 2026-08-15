defmodule Badger.Units do
  @moduledoc """
  BTC ↔ satoshi conversions at the Bitcoin Core JSON-RPC boundary.

  All math goes through Decimal; sats are integers. BTC amounts
  arrive as whatever JSON decoding produced — floats for real
  amounts, possibly an integer for exact zero — so every input form
  is accepted.
  """

  @sats_per_btc 100_000_000

  @doc "Converts a BTC amount (integer, float, or Decimal) to integer sats."
  @spec btc_to_sats(number() | Decimal.t()) :: non_neg_integer()
  def btc_to_sats(btc) when is_integer(btc) and btc >= 0, do: btc * @sats_per_btc

  def btc_to_sats(btc) when is_float(btc) and btc >= 0,
    do: btc |> Decimal.from_float() |> btc_to_sats()

  def btc_to_sats(%Decimal{} = btc) do
    btc
    |> Decimal.mult(@sats_per_btc)
    |> Decimal.round(0, :floor)
    |> Decimal.to_integer()
  end

  @doc """
  Converts integer sats to a BTC float for Bitcoin Core JSON-RPC.
  Rounds through Decimal first; `createrawtransaction` expects numeric
  (not string) values in JSON. Safe for BTC amounts: IEEE 754
  represents all 8-decimal BTC values exactly up to ~0.04 BTC and
  rounds correctly for larger practical amounts.
  """
  @spec sats_to_btc_number(non_neg_integer()) :: float()
  def sats_to_btc_number(sats) when is_integer(sats) and sats >= 0 do
    sats
    |> Decimal.new()
    |> Decimal.div(@sats_per_btc)
    |> Decimal.to_float()
  end
end
