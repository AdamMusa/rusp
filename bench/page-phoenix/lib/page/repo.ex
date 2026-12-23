defmodule Page.Repo do
  use Ecto.Repo, otp_app: :page, adapter: Ecto.Adapters.SQLite3
end
