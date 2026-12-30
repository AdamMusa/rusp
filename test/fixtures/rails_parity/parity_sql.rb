# The Rails 8.1 app's ParitySql (examples/rails_parity/app/models/parity_sql.rb
# is Rusp's): the statements a case runs, from sql.active_record.
module ParitySql
  def self.subscribe(list)
    ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _start, _finish, _id, payload|
      list << payload[:sql].to_s unless payload[:name].to_s == "SCHEMA"
    end
  end
end
