# ApplicationCable::Connection: the session_token cookie (signed in the original app's cookie format)
# names a session; its user is the connection's.
class ApplicationConnection < Rusp::CableConnection
  def connect
    token = cookies.signed["session_token"]
    reject_unauthorized_connection if token.nil? || token.empty?
    s = Session.find_by(token: token)
    reject_unauthorized_connection if s.nil?
    u = User.find_by(id: s.user_id)
    reject_unauthorized_connection if u.nil?
    self[:user_id] = u.id.to_i
    self[:user_name] = u.name.to_s
  end
end
