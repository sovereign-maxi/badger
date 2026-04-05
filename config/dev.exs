import Config

config :logger, level: :debug

config :badger,
  rpc_user: "bitcoin",
  rpc_password: "password"
