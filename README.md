# Badger

Honey Badger don't care.

Stateless Bitcoin Core primitives: JSON-RPC client, Taproot address derivation, deposit watching, UTXO selection, and raw transaction construction. Products depend on Badger for all Bitcoin chain interactions.

Source: [github.com/sovereign-maxi/badger](https://github.com/sovereign-maxi/badger)

## Installation

Add `badger` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:badger, path: "../badger"}
  ]
end
```

## Overview

```
┌─────────────────────────────────────────────────────────────────┐
│                            badger                               │
│                                                                 │
│  ┌───────────────┐  ┌──────────────┐  ┌──────────────────────┐  │
│  │    Client     │  │   Address    │  │      TxBuilder       │  │
│  │ (JSON-RPC)    │  │ (P2TR derive)│  │  (UTXO + raw tx)     │  │
│  └───────┬───────┘  └──────────────┘  └──────────────────────┘  │
│          │                                                      │
│  ┌───────┴───────┐                                              │
│  │    Poller     │                                              │
│  │(deposit watch)│                                              │
│  └───────────────┘                                              │
│                                                                 │
│  Stateless — the consuming app manages persistence and          │
│  lifecycle. Poller is the only stateful component (GenServer).  │
└─────────────────────────────────────────────────────────────────┘
```

## Modules

| Module | Purpose |
|--------|---------|
| `Badger.Client` | Bitcoin Core JSON-RPC client — `getblockchaininfo/0`, `listsinceblock/1`, `gettransaction/1`, `getbalance/0`, `estimatesmartfee/1`, `createrawtransaction/2`, `sendrawtransaction/1`, `listunspent/0`, `getdescriptorinfo/1`, `deriveaddresses/2`, `health_check/0` |
| `Badger.Address` | Taproot P2TR address derivation — `derive/2` |
| `Badger.Poller` | GenServer deposit watcher — `start_link/1` with callback-driven lifecycle |
| `Badger.TxBuilder` | UTXO selection and raw tx construction — `build_payout/3`, `build_refund/3` |

## Usage

### JSON-RPC Client

```elixir
alias Badger.Client

# Blockchain info
{:ok, info} = Client.getblockchaininfo()

# List transactions since block
{:ok, %{transactions: txs, lastblock: hash}} = Client.listsinceblock(block_hash)

# Get transaction details
{:ok, %{confirmations: confs, amount: amt}} = Client.gettransaction(txid)

# Wallet balance (BTC)
{:ok, balance_btc} = Client.getbalance()

# Fee estimation (returns sat/vB)
{:ok, sat_per_vb} = Client.estimatesmartfee(6)

# Health check
:ok = Client.health_check()
```

### Taproot Address Derivation

```elixir
# Derive a P2TR address at index 0
{:ok, address} = Badger.Address.derive(frost_aggregate_pubkey, 0)

# Sequential indexes produce unique addresses
{:ok, addr_1} = Badger.Address.derive(frost_aggregate_pubkey, 1)
{:ok, addr_2} = Badger.Address.derive(frost_aggregate_pubkey, 2)
```

### Deposit Watching

```elixir
# Start the poller in your supervision tree
{:ok, _pid} = Badger.Poller.start_link(
  lookup_address: fn address -> MyApp.lookup_swap(address) end,
  on_deposit: fn info -> MyApp.handle_deposit(info) end,
  on_confirmation: fn info -> MyApp.handle_confirmation(info) end,
  on_confirmed: fn info -> MyApp.handle_confirmed(info) end,
  on_unconfirmed: fn info -> MyApp.handle_unconfirmed(info) end,
  on_reorg: fn info -> MyApp.handle_reorg(info) end,
  on_balance: fn info -> MyApp.handle_balance(info) end,
  on_health: fn info -> MyApp.handle_health(info) end,
  confirmations: 3,
  poll_interval_ms: 10_000,
  balance_interval_ms: 30_000,
  health_interval_ms: 60_000,
  max_tracked: 10_000,
  last_block_hash: stored_block_hash
)
```

### Transaction Building

```elixir
alias Badger.TxBuilder

# Build an unsigned payout transaction (queries fee rate + UTXOs)
{:ok, raw_hex} = TxBuilder.build_payout("bc1p_recipient...", 50_000)

# Build with explicit fee rate (sat/vB)
{:ok, raw_hex} = TxBuilder.build_payout("bc1p_recipient...", 50_000, 10.0)

# Build an unsigned refund transaction
{:ok, raw_hex} = TxBuilder.build_refund("bc1p_refund...", 100_000)
```

## Callbacks

The Poller accepts callback functions for each lifecycle event. All callbacks are optional except `:lookup_address`. Callbacks run on a single serialized dispatcher process — in emission order, never concurrently, and never blocking the poller.

**Delivery is at-least-once.** After a restart, `on_deposit` / `on_confirmed` re-fire for transactions still inside the `listsinceblock` window. Consumers must dedupe by `txid` and keep credit decisions idempotent. Confirmed deposits are evicted only once buried under `:finality_depth` blocks (default 100), so a reorg of a credited deposit can always still fire `on_unconfirmed`.

| Callback | Fired When | Payload |
|----------|-----------|---------|
| `:on_deposit` | New deposit detected | `%{ref, txid, address, amount_sats, confirmations}` |
| `:on_confirmation` | Confirmation count increases | `%{ref, txid, confirmations, required}` |
| `:on_confirmed` | Required confirmations reached (once) | `%{ref, txid, confirmations, required}` |
| `:on_reorg` | Confirmation count decreases | `%{ref, txid, previous_confirmations, confirmations}` |
| `:on_unconfirmed` | Confirmed deposit drops below threshold (always preceded by `:on_reorg`) | `%{ref, txid, previous_confirmations, confirmations, required}` |
| `:on_balance` | Wallet balance synced | `%{total_balance, previous_balance}` |
| `:on_health` | Health check runs | `%{status, block_height}` |

## Architecture

Badger is a **stateless library** — all functions read config from application environment and return results without maintaining connections or state. The single exception is `Badger.Poller`, a GenServer that polls `listsinceblock` and tracks pending confirmations in memory. The consuming application owns persistence, lifecycle, and supervision.

**Error handling** follows `{:ok, result} | {:error, reason}` throughout. The Client normalizes Bitcoin Core's JSON-RPC responses with type guards on all return values, handling RPC errors, null results, HTTP errors, and connection errors. The Poller catches callback and lookup exceptions to prevent crashes.

## Configuration

```elixir
# config/config.exs
config :badger,
  rpc_url: "http://127.0.0.1:8332",      # MUST be trusted network / localhost
  rpc_user: "bitcoin",
  rpc_password: "password",
  finch_name: Badger.Finch,               # Finch pool name (must be started by your app)
  timeout_ms: 10_000,                     # RPC receive timeout (default: 10s)
  pool_change_address: "bc1p..."          # Change address for TxBuilder

# config/test.exs — swap client for mock
config :badger, client: Badger.MockClient
```

## Development

### Pre-commit Hook

```bash
git config core.hooksPath hooks
```

### Testing

```bash
# Run all tests
mix test

# Unit tests (pure functions, no GenServers)
mix test test/unit/

# Integration tests (Poller GenServer with mock client)
mix test test/integration/

# Code style
mix credo --strict

# Formatting
mix format --check-formatted

# Dialyzer
mix dialyzer
```

## Dependencies

```elixir
defp deps do
  [
    {:core, path: "../core"},
    {:jason, "~> 1.4"},
    {:finch, "~> 0.18"}
  ]
end
```

## License

MIT. See [LICENSE](LICENSE).
