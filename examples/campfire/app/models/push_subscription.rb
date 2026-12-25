class PushSubscription < ApplicationRecord
  self.table_name = "push_subscriptions"
  belongs_to :user

  PERMITTED_ENDPOINT_HOSTS = %w[jmt17.google.com fcm.googleapis.com updates.push.services.mozilla.com web.push.apple.com notify.windows.com]

  # https on the default port, on one of the browser vendors' push services.
  def self.permitted_endpoint?(endpoint)
    e = endpoint.to_s
    return false unless e.start_with?("https://")
    rest = e[8, e.length - 8].to_s
    slash = rest.index("/")
    host = slash ? rest[0, slash].to_s : rest
    return false if host.include?(":") && !host.end_with?(":443")
    host = host.delete_suffix(":443").downcase
    PERMITTED_ENDPOINT_HOSTS.any? { |p| host == p || host.end_with?("." + p) }
  end
end
