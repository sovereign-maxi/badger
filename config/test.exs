import Config

config :logger, level: :warning

config :badger,
  client: Badger.MockClient,
  rpc_user: "test",
  rpc_password: "test",
  pool_change_address: "bc1p_test_change_address"
