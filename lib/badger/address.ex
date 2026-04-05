defmodule Badger.Address do
  @moduledoc """
  Taproot P2TR address derivation via Bitcoin Core descriptors.

  Derives unique deposit addresses using the FROST aggregate public key
  as the Taproot internal key. This module is stateless — the calling
  application manages derivation indexes and address-to-entity mappings.
  """

  # x-only pubkey (32 bytes = 64 hex chars) or compressed pubkey (33 bytes = 66 hex chars).
  @valid_hex_lengths [64, 66]

  @doc "Derive a Taproot address at the given derivation index."
  @spec derive(frost_pubkey :: String.t(), index :: non_neg_integer()) ::
          {:ok, String.t()} | {:error, term()}
  def derive(frost_pubkey, index)
      when is_binary(frost_pubkey) and is_integer(index) and index >= 0 do
    with :ok <- validate_pubkey(frost_pubkey) do
      descriptor = "tr(#{frost_pubkey})"

      with {:ok, %{descriptor: checksummed}} <- client().getdescriptorinfo(descriptor),
           {:ok, [address | _]} <- client().deriveaddresses(checksummed, [index, index]) do
        {:ok, address}
      end
    end
  end

  def derive(_, _), do: {:error, :invalid_params}

  defp validate_pubkey(hex) when byte_size(hex) in @valid_hex_lengths do
    if String.match?(hex, ~r/\A[0-9a-fA-F]+\z/) do
      :ok
    else
      {:error, :invalid_pubkey}
    end
  end

  defp validate_pubkey(_), do: {:error, :invalid_pubkey}

  defp client do
    Application.get_env(:badger, :client, Badger.Client)
  end
end
