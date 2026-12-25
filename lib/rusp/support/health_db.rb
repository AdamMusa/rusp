# The database probe of the health check (see rusp/support/health).
module Rusp
  #: () -> bool
  def self.health_database_ok?
    rows = DB.execute("SELECT 1 AS ok")
    !rows.empty?
  end
end
