import Config

config :hello, HelloWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PORT") || String.replace(System.get_env("PORTS") || "3006", ~r/-.*/, ""))]
