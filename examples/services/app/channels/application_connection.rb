# WebSockets authenticate with the same signed session cookie as pages.
class ApplicationConnection < Facet::CableConnection
  def connect
    raw = cookies.signed_get("session_token")
    s = raw.nil? ? nil : Session.find_by(token: raw.dup.force_encoding(Encoding::UTF_8))
    reject_unauthorized_connection if s.nil?
    self[:user_id] = s.user_id
  end
end
