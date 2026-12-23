# Cross-site WebSocket hijacking: a browser opens a WebSocket to any site
# a page names, with that site's cookies, and the WebSocket handshake is
# not subject to CORS. A connection whose `connect` authenticates from the
# session cookie would then be the victim's, driven by the hostile page.
# Browsers always send Origin on a WebSocket handshake, so the server must
# check it (Rails: allowed_request_origins / allow_same_origin_as_host).
#
# Allowed: no Origin header (not a browser: an API client, a test), an
# Origin whose host[:port] is the request's Host, or one listed in
# FACET_CABLE_ORIGINS / Facet.cable_allowed_origins ("*" allows any).
# Anything else gets 403 before the handshake.
module Facet
  $facet_cable_origins = (ENV["FACET_CABLE_ORIGINS"] || "").split(",").map { |o| o.strip.downcase.delete_suffix("/") }.reject(&:empty?)

  # Facet.cable_allowed_origins "https://app.example.com", "https://admin.example.com"
  def self.cable_allowed_origins(*origins)
    origins.each { |o| $facet_cable_origins << o.to_s.strip.downcase.delete_suffix("/") }
    nil
  end

  #: (String?, String?) -> bool
  def self.cable_origin_allowed?(origin, host)
    return true if origin.nil? || origin.empty?
    list = $facet_cable_origins
    o = origin.strip.downcase.delete_suffix("/")
    return true if list.include?("*") || list.include?(o)
    # An explicit CORS allow-list (a frontend served from another origin)
    # is trusted for WebSockets too; a CORS "*" is not.
    cors = APP.cors
    return true if cors && !cors.origins.include?("*") && cors.origins.include?(origin.strip)
    auth = if o.start_with?("https://")
             o[8..].to_s
           elsif o.start_with?("http://")
             o[7..].to_s
           else
             return false # "null" (sandboxed frames, file:), other schemes
           end
    h = host.to_s.strip.downcase
    !h.empty? && auth == h
  end
end
