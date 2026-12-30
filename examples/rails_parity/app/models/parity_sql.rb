# The statements a case runs, from the sql.active_record event
# (test/fixtures/rails_parity/parity_sql.rb is the Rails app's copy).
module ParitySql
  def self.subscribe(list)
    Rusp.subscribe("sql.active_record") do |e|
      list << e[:sql].to_s + " | " + e[:name].to_s + " | " + e[:binds].to_s unless e[:name].to_s == "SCHEMA"
    end
  end
end
