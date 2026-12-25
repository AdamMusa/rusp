# Signed URLs (Laravel's URL::signedRoute / temporarySignedRoute): a link
# that proves the app made it, optionally until a time, with no session
# and no table -- unsubscribe links, one-click confirmations, links in
# emails to resources whose ids should not be guessable.
#
#   url = Facet.signed_url(unsubscribe_path(user), expires_in: 7 * 86_400)
#   # => "/users/5/unsubscribe?expires=1798704000&signature=9f2c..."
#   signed_url(download_path(file), expires_in: 300)   # in a controller or view
#
#   class UnsubscribesController < ApplicationController
#     require_valid_signature only: [:show]            # 403 unless signed and current
#     def show
#       ...
#     end
#   end
#   request_signature_valid?                           # or test it yourself
#
# The signature is HMAC-SHA256, keyed from SECRET_KEY_BASE (rotations in
# SECRET_KEY_BASE_FALLBACKS still verify), over the path and the query
# without `signature`: changing the path, any parameter or the expiry
# breaks it. The host is not signed (one link works behind any of the
# app's names), as Laravel's `absolute: false`.
module Facet
  SIGNED_URL_PURPOSE = "signed url"

  # path ("/x?a=1") -> path with expires= (when expires_in is given) and signature=
  #: (String, ?expires_in: untyped) -> String
  def self.signed_url(path, expires_in: nil)
    p = path.to_s
    p += (p.include?("?") ? "&" : "?") + "expires=" + (Time.now.to_i + expires_in.to_i).to_s unless expires_in.nil?
    sig = Facet.hmac_sha256_hex(Facet.derive_key(Facet.secret, SIGNED_URL_PURPOSE), p)
    p + (p.include?("?") ? "&" : "?") + "signature=" + sig
  end

  # Is target ("/path?query") signed by this app (or a fallback secret) and
  # not expired?
  #: (String) -> bool
  def self.signed_url_valid?(target)
    t = target.to_s
    i = t.rindex("signature=")
    return false if i.nil? || i == 0
    sep = t[i - 1].to_s
    return false unless sep == "?" || sep == "&"
    sig = t[(i + 10)..].to_s
    return false if sig.include?("&") || sig.bytesize != 64
    signed = t[0, i - 1].to_s
    q = signed.index("?")
    if q
      # (at most 18 digits: a longer number overflowed Integer -- a 500 --
      # before the signature was even checked; the app never signs one)
      return false if signed[(q + 1)..].to_s.match?(/(?:\A|&)expires=\d{19,}\z/)
      m = signed[(q + 1)..].to_s.match(/(?:\A|&)expires=(\d+)\z/)
      return false if m && m[1].to_s.to_i < Time.now.to_i
    end
    Facet.secrets.each do |sec|
      return true if Facet.secure_compare(Facet.hmac_sha256_hex(Facet.derive_key(sec, SIGNED_URL_PURPOSE), signed), sig)
    end
    false
  end

  class Controller
    def signed_url(path, expires_in: nil)
      Facet.signed_url(path, expires_in: expires_in)
    end

    def request_signature_valid?
      Facet.signed_url_valid?(request.target)
    end

    # require_valid_signature only: [:show]: a before_action answering 403.
    def self.require_valid_signature(only: nil, except: nil)
      before_action :facet_require_signature, only: only, except: except
    end

    def facet_require_signature
      render plain: "Invalid or expired signature\n", status: :forbidden unless request_signature_valid?
    end
  end
end
