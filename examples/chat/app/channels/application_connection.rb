# Authenticates WebSocket connections. Browsers cannot set headers on a
# WebSocket, so the API token comes as ?token=... on the cable URL.
class ApplicationConnection < Facet::CableConnection
  def connect
    raw = params[:token].to_s
    bar = raw.index("|")
    reject_unauthorized_connection if bar.nil?
    token = Facet::ApiToken.find_by(id: raw[0, bar].to_i)
    reject_unauthorized_connection if token.nil? || token.expired?
    digest = Digest::SHA256.hexdigest(raw[(bar + 1)..].to_s)
    reject_unauthorized_connection unless Facet.secure_compare(digest, token.read_attribute("token_digest").to_s)
    self[:user_id] = token.read_attribute("owner_id")
  end
end
