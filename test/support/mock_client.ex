defmodule Badger.MockClient do
  @moduledoc """
  Mock Bitcoin Core JSON-RPC client for testing.

  Returns configurable responses stored in a shared ETS table so mock
  responses set in the test process are visible to GenServer processes.
  Falls back to sensible defaults when no override is set.
  """

  @mock_table Badger.MockClient

  # --- Setup ---

  @doc "Ensure the mock ETS table exists. Called automatically on first use."
  @spec ensure_table() :: :ok
  def ensure_table do
    if :ets.whereis(@mock_table) == :undefined do
      :ets.new(@mock_table, [:set, :public, :named_table, read_concurrency: true])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # --- Mock Configuration ---

  @doc "Set a mock response for a given RPC method."
  @spec set_response(atom() | tuple(), term()) :: :ok
  def set_response(method, response) do
    ensure_table()
    :ets.insert(@mock_table, {method, response})
    :ok
  end

  @doc "Clear all mock responses."
  @spec clear_responses() :: :ok
  def clear_responses do
    ensure_table()
    :ets.delete_all_objects(@mock_table)
    :ok
  end

  # --- Public API (mirrors Badger.Client) ---

  @doc false
  def getblockchaininfo do
    get_response(
      :getblockchaininfo,
      {:ok,
       %{
         "blocks" => 850_000,
         "bestblockhash" => "00000000000000000001abc123",
         "initialblockdownload" => false,
         "chain" => "main"
       }}
    )
  end

  @doc false
  def listsinceblock(block_hash \\ nil) do
    case get_response({:listsinceblock, block_hash}, :no_override) do
      :no_override ->
        get_response(
          :listsinceblock,
          {:ok,
           %{
             transactions: [],
             lastblock: "00000000000000000001abc123"
           }}
        )

      result ->
        result
    end
  end

  @doc false
  def gettransaction(txid) do
    case get_response({:gettransaction, txid}, :no_override) do
      :no_override ->
        get_response(
          :gettransaction,
          {:ok,
           %{
             confirmations: 6,
             amount: 0.001,
             txid: txid
           }}
        )

      result ->
        result
    end
  end

  @doc false
  def getbalance do
    get_response(:getbalance, {:ok, 1.5})
  end

  @doc false
  def estimatesmartfee(conf_target \\ 6) do
    case get_response({:estimatesmartfee, conf_target}, :no_override) do
      :no_override ->
        get_response(:estimatesmartfee, {:ok, 5.0})

      result ->
        result
    end
  end

  @doc false
  def createrawtransaction(inputs, outputs) do
    case get_response({:createrawtransaction, inputs, outputs}, :no_override) do
      :no_override ->
        get_response(:createrawtransaction, {:ok, "0200000001abcdef..."})

      result ->
        result
    end
  end

  @doc false
  def sendrawtransaction(hex) do
    case get_response({:sendrawtransaction, hex}, :no_override) do
      :no_override ->
        get_response(:sendrawtransaction, {:ok, "abc123txid"})

      result ->
        result
    end
  end

  @doc false
  def listunspent do
    get_response(
      :listunspent,
      {:ok,
       [
         %{
           "txid" => "utxo_tx_1",
           "vout" => 0,
           "amount" => 0.5,
           "confirmations" => 10,
           "address" => "bc1p_mock_address"
         },
         %{
           "txid" => "utxo_tx_2",
           "vout" => 1,
           "amount" => 0.3,
           "confirmations" => 5,
           "address" => "bc1p_mock_address"
         }
       ]}
    )
  end

  @doc false
  def getdescriptorinfo(descriptor) do
    case get_response({:getdescriptorinfo, descriptor}, :no_override) do
      :no_override ->
        get_response(
          :getdescriptorinfo,
          {:ok,
           %{
             descriptor: descriptor <> "#checksum",
             checksum: "checksum"
           }}
        )

      result ->
        result
    end
  end

  @doc false
  def deriveaddresses(descriptor, range) do
    case get_response({:deriveaddresses, descriptor, range}, :no_override) do
      :no_override ->
        [_start, stop] = range
        address = "bc1p_derived_#{stop}"
        get_response(:deriveaddresses, {:ok, [address]})

      result ->
        result
    end
  end

  @doc false
  def health_check do
    get_response(:health_check, :ok)
  end

  @doc false
  def getblockheader(block_hash) do
    case get_response({:getblockheader, block_hash}, :no_override) do
      :no_override ->
        get_response(
          :getblockheader,
          {:ok, %{previous_block_hash: "00000000000000000000prev456"}}
        )

      result ->
        result
    end
  end

  # --- Private Helpers ---

  defp get_response(method, default) do
    ensure_table()

    case :ets.lookup(@mock_table, method) do
      [{^method, response}] -> response
      [] -> default
    end
  end
end
