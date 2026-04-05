import Config

config :badger,
  rpc_url: "http://127.0.0.1:8332",
  finch_name: Badger.Finch

config :logger, level: :info

import_config "#{config_env()}.exs"
