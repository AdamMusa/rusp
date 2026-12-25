# Rusp::WebPush -- sending Web Push notifications (the web-push gem made
# small): the message encrypted for the subscriber (RFC 8291: ECDH P-256 +
# HKDF into one aes128gcm record, RFC 8188), the sender identified by a
# VAPID token (RFC 8292: an ES256 JWT), POSTed to the subscription's
# endpoint through Rusp::HTTP.
#
#   require "rusp/net/web_push"
#   vapid = Rusp::WebPush::Vapid.new(subject: "mailto:ops@example.com",
#                                     public_key: ENV["VAPID_PUBLIC_KEY"], private_key: ENV["VAPID_PRIVATE_KEY"])
#   Rusp::WebPush.deliver(endpoint: sub.endpoint, p256dh: sub.p256dh_key, auth: sub.auth_key,
#                          message: JSON.generate(payload), vapid: vapid, urgency: "high")
#     # raises Rusp::WebPush::ExpiredSubscription (404/410: forget the subscription),
#     # Rusp::WebPush::ResponseError (any other non-2xx), Rusp::HTTP::Error (network)
#   Rusp::WebPush::Vapid.generate          # -> [public_key, private_key], base64url like the gem's
#
# Keys are base64url (padded or not) as browsers and the web-push gem give
# them. A delivery blocks while it talks to the push service, so call it
# from a background job (Rusp::Job), not from a request. The connection
# refuses private and loopback addresses (Rusp::HTTP's public-only check
# on the connected socket), as a push endpoint comes from a browser.
require_relative "p256"
require_relative "../crypto/aes_gcm"
require_relative "../crypto/base64"
require_relative "../crypto/secure_random"
require_relative "http_client"

module Rusp
  module WebPush
    class Error < StandardError; end
    class ExpiredSubscription < Error; end

    class ResponseError < Error
      attr_reader :status #: Integer

      #: (Integer, String) -> void
      def initialize(status, msg)
        super(msg)
        @status = status
      end
    end

    RECORD_SIZE = 4096 # the aes128gcm record size the header announces (one record)
    MAX_MESSAGE = RECORD_SIZE - 86 - 16 - 1 # header (86), tag (16), delimiter (1)

    # A sender identity: a P-256 key pair and a contact (mailto: or https:).
    class Vapid
      attr_reader :subject #: String
      attr_reader :public_key #: String
      attr_reader :public_bytes #: String
      attr_reader :private_bytes #: String

      #: (subject: String, public_key: String, private_key: String) -> void
      def initialize(subject:, public_key:, private_key:)
        @subject = subject
        @public_key = WebPush.encode64url(WebPush.decode64url(public_key))
        @public_bytes = WebPush.decode64url(public_key)
        @private_bytes = WebPush.decode64url(private_key)
        raise ArgumentError, "VAPID private key: 32 bytes expected" unless @private_bytes.bytesize == 32
        raise ArgumentError, "VAPID public key does not match the private key" unless P256.public_key(@private_bytes) == @public_bytes
      end

      # -> [public_key, private_key] (base64url, unpadded)
      #: () -> Array[String]
      def self.generate
        pair = P256.keypair
        [WebPush.encode64url(pair[1]), WebPush.encode64url(pair[0])]
      end

      # The Authorization header for a push service at `audience`
      # ("https://host"): a JWT valid for 12 hours (RFC 8292 3).
      #: (String, ?Integer) -> String
      def authorization(audience, now = Time.now.to_i)
        header = WebPush.encode64url("{\"typ\":\"JWT\",\"alg\":\"ES256\"}")
        claims = WebPush.encode64url(JSON.generate({ "aud" => audience, "exp" => now + 12 * 3600, "sub" => @subject }))
        signing = header + "." + claims
        "vapid t=" + signing + "." + WebPush.encode64url(P256.sign(@private_bytes, signing)) + ",k=" + @public_key
      end
    end

    #: (String) -> String
    def self.decode64url(s)
      t = s.to_s.strip.tr("+/", "-_").delete("=")
      Base64.urlsafe_decode64(t + "=" * ((4 - t.bytesize % 4) % 4)).b
    end

    #: (String) -> String
    def self.encode64url(bin)
      Base64.urlsafe_encode64(bin.b, padding: false)
    end

    # The aes128gcm body for one subscriber (RFC 8291 3.4, RFC 8188 2):
    # salt(16) || record size(4) || key id length(1) || sender's public key(65)
    # || AES-128-GCM(message || 0x02). `as_private` and `salt` are for tests
    # (RFC 8291 appendix A); by default both are fresh per message.
    #: (String, String, String, ?as_private: String?, ?salt: String?) -> String
    def self.encrypt(message, p256dh, auth, as_private: nil, salt: nil)
      ua_public = WebPush.decode64url(p256dh)
      secret = WebPush.decode64url(auth)
      raise ArgumentError, "p256dh: a 65-byte uncompressed P-256 point expected" unless ua_public.bytesize == 65
      raise ArgumentError, "auth: a 16-byte secret expected" unless secret.bytesize == 16
      msg = message.to_s.b
      raise ArgumentError, "message too long for one record (#{msg.bytesize} > #{MAX_MESSAGE} bytes)" if msg.bytesize > MAX_MESSAGE
      priv = as_private
      as_public = ""
      if priv.nil?
        pair = P256.keypair
        priv = pair[0]
        as_public = pair[1]
      else
        as_public = P256.public_key(priv).to_s
        raise ArgumentError, "as_private: not a P-256 private key" if as_public.empty?
      end
      shared = P256.shared(priv, ua_public)
      raise ArgumentError, "p256dh is not a P-256 point" if shared.nil?
      ikm = Crypto.hkdf(shared, secret, "WebPush: info\0".b + ua_public + as_public, 32)
      s = salt.nil? ? SecureRandom.random_bytes(16) : salt.b
      cek = Crypto.hkdf(ikm, s, "Content-Encoding: aes128gcm\0".b, 16)
      nonce = Crypto.hkdf(ikm, s, "Content-Encoding: nonce\0".b, 12)
      sealed = Crypto.seal(cek, nonce, "".b, msg + "\x02".b)
      # record size 4096 (00 00 10 00), key id length 65 (0x41)
      s + "\x00\x00\x10\x00\x41".b + as_public + sealed
    end

    # POSTs `message` to the subscription; answers the push service's
    # response (2xx). `ttl` seconds the service may hold it (the gem's
    # default: four weeks), `urgency` very-low/low/normal/high (RFC 8030 5.3).
    #: (endpoint: String, p256dh: String, auth: String, message: String, vapid: Rusp::WebPush::Vapid, ?ttl: Integer, ?urgency: String, ?timeout: Integer) -> Rusp::HTTPResponse
    def self.deliver(endpoint:, p256dh:, auth:, message:, vapid:, ttl: 2_419_200, urgency: "normal", timeout: 10)
      url = endpoint.to_s
      raise ArgumentError, "a push endpoint is an https URL" unless url.start_with?("https://")
      rest = url.byteslice(8, url.bytesize - 8).to_s
      slash = rest.index("/")
      host = slash.nil? ? rest : rest.byteslice(0, slash).to_s
      body = WebPush.encrypt(message, p256dh, auth)
      headers = {
        "Content-Type" => "application/octet-stream",
        "Content-Encoding" => "aes128gcm",
        "TTL" => ttl.to_s,
        "Urgency" => urgency,
        "Authorization" => vapid.authorization("https://" + host.delete_suffix(":443"))
      }
      was = $rusp_http_public_only
      $rusp_http_public_only = true
      res = nil
      begin
        res = HTTP.post(url, body: body, headers: headers, timeout: timeout, redirects: 0)
      ensure
        $rusp_http_public_only = was
      end
      st = res.status
      raise ExpiredSubscription, "push subscription gone (#{st})" if st == 404 || st == 410
      raise ResponseError.new(st, "push service answered #{st}: #{res.body.to_s.byteslice(0, 200)}") unless res.ok?
      res
    end
  end
end
