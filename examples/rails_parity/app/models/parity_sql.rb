# The statements a case runs, from the sql.active_record event (the same
# file in the Rails app regen.sh makes).
module ParitySql
  def self.subscribe(list)
    ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _start, _finish, _id, payload|
      list << payload[:sql].to_s unless payload[:name].to_s == "SCHEMA"
    end
  end
end
