defmodule Badger.Client do
  @moduledoc """
  Anti-corruption layer over Bitcoin Core JSON-RPC.

  All Bitcoin Core interaction MUST go through this module. Uses Finch for
  HTTP transport with Basic Auth. Normalises RPC responses into clean
  `{:ok, result}` / `{:error, reason}` tuples.

  The RPC endpoint MUST be on a trusted network (localhost or encrypted
  tunnel). It has full control over wallet funds — never expose it to
  untrusted networks.

  ## Configuration

      config :badger,
        rpc_url: "http://127.0.0.1:8332",
        rpc_user: "bitcoin",           # required
        rpc_password: "changeme",      # required
        finch_name: Badger.Finch,
        timeout_ms: 10_000
  """

  require Logger

  @default_timeout_ms 10_000

  # BTC/kvB to sat/vB: 1 BTC = 100,000,000 sats, 1 kvB = 1000 vB.
  @sats_per_kvb Decimal.new(100_000)

  # --- Public API ---

  @doc "Return blockchain state including sync status and block height."
  @spec getblockchaininfo() :: {:ok, map()} | {:error, term()}
  def getblockchaininfo do
    case rpc_call("getblockchaininfo") do
      {:ok, result} when is_map(result) -> {:ok, result}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Return all transactions since a given block hash."
  @spec listsinceblock(block_hash :: String.t() | nil) ::
          {:ok, %{transactions: [map()], lastblock: String.t()}} | {:error, term()}
  def listsinceblock(block_hash \\ nil) do
    params = if block_hash, do: [block_hash], else: []

    case rpc_call("listsinceblock", params) do
      {:ok, %{"transactions" => txs, "lastblock" => lastblock}}
      when is_list(txs) and is_binary(lastblock) ->
        {:ok, %{transactions: txs, lastblock: lastblock}}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc "Return detailed information about a wallet transaction."
  @spec gettransaction(txid :: String.t()) ::
          {:ok, %{confirmations: integer(), amount: float(), txid: String.t()}}
          | {:error, term()}
  def gettransaction(txid) do
    case rpc_call("gettransaction", [txid]) do
      {:ok, %{"confirmations" => confs, "amount" => amount, "txid" => tx_id}}
      when is_integer(confs) and is_number(amount) ->
        {:ok, %{confirmations: confs, amount: amount, txid: tx_id}}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc ~S|Return the chain the node is on: "main", "test", "signet", or "regtest".|
  @spec chain() :: {:ok, String.t()} | {:error, term()}
  def chain do
    case getblockchaininfo() do
      {:ok, %{"chain" => chain}} when is_binary(chain) -> {:ok, chain}
      {:ok, _} -> {:error, :unexpected_response}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Return the previous block hash for a block, or nil at genesis.
  Used by the Poller to anchor its first checkpoint one block deep so
  deposits confirming in the tip block are not skipped at boot.
  """
  @spec getblockheader(block_hash :: String.t()) ::
          {:ok, %{previous_block_hash: String.t() | nil}} | {:error, term()}
  def getblockheader(block_hash) do
    case rpc_call("getblockheader", [block_hash]) do
      {:ok, %{"previousblockhash" => prev}} when is_binary(prev) ->
        {:ok, %{previous_block_hash: prev}}

      {:ok, %{"hash" => _}} ->
        {:ok, %{previous_block_hash: nil}}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc "Return the wallet balance in BTC."
  @spec getbalance() :: {:ok, float()} | {:error, term()}
  def getbalance do
    case rpc_call("getbalance") do
      {:ok, balance} when is_number(balance) -> {:ok, balance}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Estimate the fee rate for confirmation within target blocks."
  @spec estimatesmartfee(conf_target :: integer()) ::
          {:ok, sat_per_vbyte :: number()} | {:error, term()}
  def estimatesmartfee(conf_target \\ 6) do
    case rpc_call("estimatesmartfee", [conf_target]) do
      {:ok, %{"feerate" => feerate}} when is_number(feerate) ->
        # Convert BTC/kvB to sat/vB.
        sat_per_vb =
          feerate
          |> Decimal.from_float()
          |> Decimal.mult(@sats_per_kvb)
          |> Decimal.to_float()

        {:ok, sat_per_vb}

      {:ok, %{"errors" => errors}} ->
        {:error, {:fee_estimation_failed, errors}}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc "Create a raw transaction from inputs and outputs."
  @spec createrawtransaction(inputs :: [map()], outputs :: [map()]) ::
          {:ok, hex :: String.t()} | {:error, term()}
  def createrawtransaction(inputs, outputs) do
    case rpc_call("createrawtransaction", [inputs, outputs]) do
      {:ok, hex} when is_binary(hex) -> {:ok, hex}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Broadcast a signed raw transaction to the network."
  @spec sendrawtransaction(hex :: String.t()) ::
          {:ok, txid :: String.t()} | {:error, term()}
  def sendrawtransaction(hex) do
    case rpc_call("sendrawtransaction", [hex]) do
      {:ok, txid} when is_binary(txid) -> {:ok, txid}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Return list of unspent transaction outputs in the wallet."
  @spec listunspent() :: {:ok, [map()]} | {:error, term()}
  def listunspent do
    case rpc_call("listunspent") do
      {:ok, utxos} when is_list(utxos) -> {:ok, utxos}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Analyse a descriptor and return its checksummed form."
  @spec getdescriptorinfo(descriptor :: String.t()) ::
          {:ok, %{descriptor: String.t(), checksum: String.t()}} | {:error, term()}
  def getdescriptorinfo(descriptor) do
    case rpc_call("getdescriptorinfo", [descriptor]) do
      {:ok, %{"descriptor" => desc, "checksum" => checksum}}
      when is_binary(desc) and is_binary(checksum) ->
        {:ok, %{descriptor: desc, checksum: checksum}}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc "Derive addresses from a descriptor at the given range."
  @spec deriveaddresses(descriptor :: String.t(), range :: integer() | [integer()]) ::
          {:ok, [String.t()]} | {:error, term()}
  def deriveaddresses(descriptor, range) do
    case rpc_call("deriveaddresses", [descriptor, range]) do
      {:ok, addresses} when is_list(addresses) -> {:ok, addresses}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Check Bitcoin Core health by verifying sync status."
  @spec health_check() :: :ok | {:error, term()}
  def health_check do
    case getblockchaininfo() do
      {:ok, %{"initialblockdownload" => false}} -> :ok
      {:ok, %{"initialblockdownload" => true}} -> {:error, :syncing}
      {:ok, _} -> {:error, :unexpected_response}
      {:error, reason} -> {:error, reason}
    end
  end

  # --- Private Helpers ---

  defp rpc_call(method, params \\ []) do
    url = Application.get_env(:badger, :rpc_url, "http://127.0.0.1:8332")
    user = Application.fetch_env!(:badger, :rpc_user)
    password = Application.fetch_env!(:badger, :rpc_password)
    finch_name = Application.get_env(:badger, :finch_name, Badger.Finch)
    timeout = Application.get_env(:badger, :timeout_ms, @default_timeout_ms)

    payload = %{
      jsonrpc: "2.0",
      id: System.unique_integer([:positive]),
      method: method,
      params: params
    }

    case Jason.encode(payload) do
      {:ok, body} ->
        headers = [
          {"content-type", "application/json"},
          {"authorization", "Basic " <> Base.encode64("#{user}:#{password}")}
        ]

        request = Finch.build(:post, url, headers, body)

        case Finch.request(request, finch_name, receive_timeout: timeout) do
          {:ok, %{status: 200, body: resp_body}} ->
            parse_rpc_response(resp_body)

          {:ok, %{status: status}} ->
            {:error, {:http_error, status}}

          {:error, reason} ->
            {:error, {:connection_error, reason}}
        end

      {:error, reason} ->
        {:error, {:json_encode, reason}}
    end
  end

  defp parse_rpc_response(resp_body) do
    case Jason.decode(resp_body) do
      {:ok, %{"error" => error}} when error != nil ->
        {:error, {:rpc_error, error}}

      {:ok, %{"result" => result}} when result != nil ->
        {:ok, result}

      {:ok, %{"result" => nil}} ->
        {:error, :null_result}

      {:ok, _} ->
        {:error, :unexpected_response}

      {:error, reason} ->
        {:error, {:json_decode, reason}}
    end
  end
end
