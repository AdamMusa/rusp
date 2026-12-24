import Config

config :cable, CableWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PORT") || String.replace(System.get_env("PORTS") || "7316", ~r/-.*/, ""))]
