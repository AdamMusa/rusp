# Cross-site WebSocket hijacking: a browser opens a WebSocket to any site
# a page names, with that site's cookies, and the WebSocket handshake is
# not subject to CORS. A connection whose `connect` authenticates from the
# session cookie would then be the victim's, driven by the hostile page.
# Browsers always send Origin on a WebSocket handshake, so the server must
# check it.
#
# Allowed: no Origin header (not a browser: an API client, a test), an
# Origin whose scheme and host[:port] are the request's own, or one listed
# in RUSP_CABLE_ORIGINS / Rusp.cable_allowed_origins ("*" allows any).
# Anything else gets 403 before the handshake. The request's scheme is
# https when TLS is terminated in front of the app (RUSP_FORCE_SSL=1) or
# the proxy says so (X-Forwarded-Proto: https); a page served over plain
# HTTP on the same host -- one a network attacker can write -- is another
# origin than the HTTPS app.
module Rusp
  $rusp_cable_origins = (ENV["RUSP_CABLE_ORIGINS"] || "").split(",").map { |o| o.strip.downcase.delete_suffix("/") }.reject(&:empty?)

  # Rusp.cable_allowed_origins "https://app.example.com", "https://admin.example.com"
  def self.cable_allowed_origins(*origins)
    origins.each { |o| $rusp_cable_origins << o.to_s.strip.downcase.delete_suffix("/") }
    nil
  end

  # The scheme the client reached the app with is https: TLS terminated in
  # front of it (RUSP_FORCE_SSL=1), or the proxy's X-Forwarded-Proto (its
  # first value). A browser cannot set that header on a WebSocket, so for
  # the Origin check it needs no RUSP_TRUST_PROXY.
  #: (String?) -> bool
  def self.cable_https?(forwarded_proto)
    return true if ENV["RUSP_FORCE_SSL"] == "1"
    p = forwarded_proto.to_s
    c = p.index(",")
    p = p[0, c].to_s if c
    p.strip.downcase == "https"
  end

  #: (String?, String?, bool) -> bool
  def self.cable_origin_allowed?(origin, host, https)
    return true if origin.nil? || origin.empty?
    list = $rusp_cable_origins
    o = origin.strip.downcase.delete_suffix("/")
    return true if list.include?("*") || list.include?(o)
    # An explicit CORS allow-list (a frontend served from another origin)
    # is trusted for WebSockets too; a CORS "*" is not.
    cors = APP.cors
    return true if cors && !cors.origins.include?("*") && cors.origins.include?(origin.strip)
    # (the scheme too: http://host is not the origin of an https app)
    auth = if o.start_with?("https://") && https
             o[8..].to_s
           elsif o.start_with?("http://") && !https
             o[7..].to_s
           else
             return false # "null" (sandboxed frames, file:), the other scheme, other schemes
           end
    h = host.to_s.strip.downcase
    !h.empty? && auth == h
  end
end
