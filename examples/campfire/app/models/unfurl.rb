# Opengraph::Metadata.from_url: link previews for the composer. Off here:
# fetching arbitrary URLs from the server needs the private-network guard the
# original app has (RestrictedHTTP::PrivateNetworkGuard); answers nil (no preview).
module Unfurl
  def self.fetch(url)
    nil
  end
end
