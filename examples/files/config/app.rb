# Runs before your models and controllers load.
require_relative "../../../lib/facet/net/http_client"   # Facet::HTTP (outbound requests)

# Sessions live in an encrypted cookie; this one expires after two weeks
# of inactivity (FACET_SESSION_EXPIRE_AFTER overrides).
Facet.session_options expire_after: ENV["FACET_SESSION_EXPIRE_AFTER"] ? nil : 14 * 86_400
Facet.content_security_policy "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'"
