# The browser-facing half of Facet: cookies, signed sessions, flash, CSRF
# protection, view rendering (templates compiled to Ruby at build time by
# `facet build`), helpers, a form builder, named-route helpers, embedded
# static assets and a cache.
require_relative "../crypto/secure_random"
require_relative "../crypto/base64"
require_relative "../crypto/digest"

module Facet
  class InvalidAuthenticityToken < Error; end

  # Facet::Record's class-level helpers live here so views and forms work
  # in apps that do not load the ORM (facet/record reopens this class).
  class Record
    # "Admin::BlogPost" -> "admin/blog_post": an "_" before each capital
    # that follows a lowercase letter or digit (the regexp
    # /([a-z\d])([A-Z])/ of ActiveSupport, as one byte scan), "::" -> "/".
    #: (String) -> String
    def self.underscore(s)
      n = s.bytesize
      out = String.new(capacity: n + 4)
      i = 0
      prev = 0
      while i < n
        c = s.getbyte(i).to_i
        if c >= 65 && c <= 90 && ((prev >= 97 && prev <= 122) || (prev >= 48 && prev <= 57))
          out << 95
        end
        if c == 58 && s.getbyte(i + 1) == 58
          out << 47
          i += 2
          prev = 47
          next
        end
        out << c
        prev = c
        i += 1
      end
      out.force_encoding(s.encoding).downcase
    end

    # "author_id" -> "Author", "first_name" -> "First name". Names repeat
    # (labels, error messages), so up to 512 answers are kept (a copy is
    # answered: callers may append to it).
    #: (String) -> String
    def self.humanize(s)
      c = HUMANIZED[s]
      return c.dup if c
      h = s.delete_suffix("_id").tr("_", " ").capitalize
      Facet.synchronize { HUMANIZED[s] = h.dup } if HUMANIZED.size < 512
      h
    end

    HUMANIZED = Params.table

    def self.truthy?(v)
      !(v.nil? || v == false || v == 0 || v == "0" || v == "" || v == "false" || v == "f" || v == "off")
    end

    def self.blank?(v)
      v.nil? || (v.is_a?(String) && v.strip.empty?) || v == false
    end

    # has_one_attached :avatar / has_many_attached :photos (facet/storage).
    # The declaration is recorded here; `facet build` reads the models and
    # generates the real `avatar` / `photos` methods (compile_attachments).
    def self.has_one_attached(name, dependent: :purge)
      ATTACHMENT_DECLS << "#{self.name}##{name}#one"
    end

    def self.has_many_attached(name, dependent: :purge)
      ATTACHMENT_DECLS << "#{self.name}##{name}#many"
    end
  end

  ATTACHMENT_DECLS = [""]
  ATTACHMENT_DECLS.pop

  # HTML that views emit without escaping (helpers return these). A
  # wrapper rather than a String subclass: a subclass of String would make
  # every String in the program a possible subclass instance, and Spinel
  # would then box all of them.
  class SafeString
    def initialize(s)
      @s = s
    end

    def to_s;        @s; end
    def to_str;      @s; end
    def html_safe?;  true; end
    def +(other);    SafeString.new(@s + Facet.out(other)); end
    def empty?;      @s.empty?; end
    def inspect;     @s.inspect; end
  end

  def self.raw(s)
    SafeString.new(s.to_s)
  end

  # HMAC-SHA256 (RFC 2104) as hex, in C (Digest.hmac), so the core does not
  # link OpenSSL.
  #: (String, String) -> String
  def self.hmac_sha256_hex(key, data)
    Digest.hex(Digest.hmac(2, key, data))
  end

  # Constant-time comparison for tokens and MACs.
  #: (String, String) -> bool
  def self.secure_compare(a, b)
    return false unless a.bytesize == b.bytesize
    r = 0
    i = 0
    n = a.bytesize
    while i < n
      r |= a.getbyte(i) ^ b.getbyte(i)
      i += 1
    end
    r == 0
  end

  # `<%= value %>`: escaped unless it is already safe HTML.
  def self.out(v)
    return v.to_s if v.is_a?(SafeString)
    escape_html(v.to_s)
  end

  # The secret every key is derived from: SECRET_KEY_BASE (or FACET_SECRET),
  # else credentials[:secret_key_base]. Without one, a well-known value is
  # used only under FACET_ENV=test; development keeps a random secret in
  # tmp/development_secret.txt (as Rails does), and every other environment
  # -- an unset FACET_ENV included -- gets a random secret made once per
  # boot in the master (Facet.run), so no deployment ever signs with a
  # public key. See docs/security.md.
  def self.secret
    s = ENV["SECRET_KEY_BASE"] || ENV["FACET_SECRET"]
    return s if s && !s.empty?
    d = $facet_dev_secret
    return d if d
    d = Facet.fallback_secret
    $facet_dev_secret = d
    d
  end

  # Redefined by facet/credentials (credentials[:secret_key_base]).
  #: () -> String
  def self.credentials_secret_key_base
    ""
  end

  #: () -> String
  def self.fallback_secret
    c = Facet.credentials_secret_key_base
    return c unless c.empty?
    env = ENV["FACET_ENV"].to_s
    return "facet-test-secret-not-for-production" if env == "test"
    if env == "development"
      path = "tmp/development_secret.txt"
      begin
        if File.exist?(path)
          v = File.read(path).strip
          return v if v.bytesize >= 64
        end
        v = SecureRandom.hex(64)
        Dir.mkdir("tmp") unless Dir.exist?("tmp")
        File.write(path, v)
        File.chmod(0o600, path)
        return v
      rescue StandardError
        return SecureRandom.hex(64)
      end
    end
    SecureRandom.hex(64)
  end

  # At boot, before any worker forks: settles the secret once (so every
  # worker shares it) and says when there is none.
  def self.check_secret
    s = ENV["SECRET_KEY_BASE"] || ENV["FACET_SECRET"]
    env = ENV["FACET_ENV"].to_s
    if s.nil? || s.empty?
      if Facet.credentials_secret_key_base.empty? && env != "development" && env != "test"
        Facet.log("WARNING: SECRET_KEY_BASE is not set; using a random secret for this boot " \
                  "(sessions, signed cookies and tokens will not survive a restart). Set SECRET_KEY_BASE.")
      end
    elsif s.bytesize < 32
      Facet.log("WARNING: SECRET_KEY_BASE is shorter than 32 bytes; use 64 random hex characters (openssl rand -hex 64)")
    end
    Facet.secret
    nil
  end

  # ---- message encryption (encrypted cookies, the session) -----------------------
  #
  # AES-256-GCM (Facet::Crypto) with a key derived from SECRET_KEY_BASE by
  # HKDF-SHA256 (cached per process). Each message has a fresh 96-bit IV;
  # the purpose (the cookie's name) is bound as associated data, so a value
  # cannot be moved to another cookie. Old secrets in
  # SECRET_KEY_BASE_FALLBACKS (comma-separated) still decrypt and verify,
  # so a secret can be rotated without logging everyone out.

  KEY_CACHE = Params.table
  $facet_decrypted_with_fallback = false

  # The current secret first, then the fallbacks.
  #: () -> Array[String]
  def self.secrets
    list = [Facet.secret]
    fb = ENV["SECRET_KEY_BASE_FALLBACKS"]
    if fb
      fb.split(",").each do |x|
        x = x.strip
        list << x unless x.empty? || list.include?(x)
      end
    end
    list
  end

  #: (String, String) -> String
  def self.derive_key(secret, purpose)
    ck = purpose + "\0" + secret
    k = KEY_CACHE[ck]
    return k if k
    k = Crypto.hkdf(secret, "facet key derivation", purpose, 32)
    Facet.synchronize { KEY_CACHE[ck] = k }
    k
  end

  ENCRYPTED_COOKIE_SALT = "authenticated encrypted cookie"

  # -> "ciphertext.iv.tag", each URL-safe Base64 ("." is outside that
  # alphabet; "--" is not a safe separator, since Base64url uses "-").
  #: (String, String) -> String
  def self.encrypt_message(plain, purpose)
    key = Facet.derive_key(Facet.secret, ENCRYPTED_COOKIE_SALT)
    iv = SecureRandom.random_bytes(12).b
    sealed = Crypto.seal(key, iv, purpose, plain.b)
    n = sealed.bytesize - 16
    Base64.urlsafe_encode64(sealed.byteslice(0, n).to_s, padding: false) + "." +
      Base64.urlsafe_encode64(iv, padding: false) + "." +
      Base64.urlsafe_encode64(sealed.byteslice(n, 16).to_s, padding: false)
  end

  # The plaintext (UTF-8), or nil if the message was not made by us under
  # this purpose. $facet_decrypted_with_fallback says whether an old secret
  # was needed (callers then re-encrypt under the current one).
  #: (String, String) -> String?
  def self.decrypt_message(msg, purpose)
    $facet_decrypted_with_fallback = false
    parts = msg.b.split(".") # (as bytes: a forged value need not be UTF-8)
    return nil unless parts.size == 3
    begin
      ct = Base64.urlsafe_decode64(parts[0].to_s).b
      iv = Base64.urlsafe_decode64(parts[1].to_s).b
      tag = Base64.urlsafe_decode64(parts[2].to_s).b
    rescue ArgumentError
      return nil
    end
    return nil unless iv.bytesize == 12 && tag.bytesize == 16
    sealed = ct + tag
    Facet.secrets.each_with_index do |sec, i|
      plain = Crypto.open(Facet.derive_key(sec, ENCRYPTED_COOKIE_SALT), iv, purpose, sealed)
      next if plain.nil?
      $facet_decrypted_with_fallback = i > 0
      return plain.force_encoding(Encoding::UTF_8)
    end
    nil
  end

  # A value with an optional expiry, as the encrypted payload carries it
  # (the expiry is enforced on read, whatever the browser does).
  #: (String, Integer) -> String
  def self.wrap_value(value, exp)
    exp > 0 ? JSON.generate({ "v" => value, "e" => exp }) : JSON.generate({ "v" => value })
  end

  # -> [value, expiry] or nil when absent, malformed or expired.
  def self.unwrap_value(plain)
    h = begin
      JSON.parse(plain)
    rescue JSON::ParserError
      nil
    end
    return nil unless h.is_a?(Hash)
    v = h["v"]
    return nil if v.nil?
    e = h["e"].to_i
    return nil if e > 0 && e < Time.now.to_i
    [v.to_s, e.to_s]
  end

  # ---- cookies & sessions ------------------------------------------------------

  class Cookies
    # Cookies read from one request (browsers keep ~180 per site).
    MAX_COOKIES = 256

    def initialize(request, response)
      @request = request
      @response = response
      @jar = nil
    end

    def jar
      j = @jar
      return j if j
      j = {}
      (@request["cookie"] || "").split(";").each do |pair|
        break if j.size >= MAX_COOKIES # hash flooding (see Params::MAX_PARAMS)
        eq = pair.index("=")
        next unless eq
        k = pair[0, eq].to_s.strip.force_encoding(Encoding::UTF_8)
        v = Params.unescape(pair[(eq + 1)..].to_s.strip)
        # (a cookie that is not UTF-8 is dropped: String methods would raise on it)
        next unless k.valid_encoding? && v.valid_encoding?
        j[k] = v
      end
      @jar = j
      j
    end

    def [](name)
      jar[name.to_s]
    end

    # cookies[:theme] = "dark"
    # cookies[:remember] = { value: "1", expires_in: 86400 * 30, httponly: true }
    def []=(name, opts)
      if opts.is_a?(Hash)
        set(name.to_s, opts[:value].to_s, expires_in: opts[:expires_in], httponly: opts[:httponly] != false,
                                           secure: opts[:secure] == true, same_site: (opts[:same_site] || "Lax").to_s,
                                           path: (opts[:path] || "/").to_s)
      else
        set(name.to_s, opts.to_s)
      end
    end

    def delete(name)
      jar.delete(name.to_s)
      @response.add_cookie("#{name}=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax")
    end

    def set(name, value, expires_in: nil, httponly: true, secure: false, same_site: "Lax", path: "/")
      jar[name] = value
      c = "#{name}=#{Cookies.escape(value)}; Path=#{path}"
      c += "; Max-Age=#{expires_in.to_i}" if expires_in
      c += "; HttpOnly" if httponly
      c += "; Secure" if secure
      c += "; SameSite=#{same_site}"
      @response.add_cookie(c)
    end

    # Tamper-proof: value--HMAC(key, name=value), the key derived from the
    # secret for this purpose and the cookie's name bound into the MAC (as
    # Rails' cookie metadata): a value signed for one cookie -- perhaps one
    # holding user input -- is not valid under another name. Old secrets
    # (SECRET_KEY_BASE_FALLBACKS) still verify.
    #: (String, String, String) -> String
    def self.signed_mac(secret, name, data)
      Facet.hmac_sha256_hex(Facet.derive_key(secret, "signed cookie"), name + "=" + data)
    end

    def signed_get(name)
      raw = self[name]
      return nil if raw.nil?
      return RailsCompat.verify_cookie(name, raw) if RailsCompat.enabled?
      sep = raw.rindex("--")
      return nil unless sep
      data = raw[0, sep].to_s
      mac = raw[(sep + 2)..].to_s
      ok = false
      Facet.secrets.each do |sec|
        ok = true if !ok && Facet.secure_compare(mac, Cookies.signed_mac(sec, name, data))
      end
      return nil unless ok
      Base64.urlsafe_decode64(data).force_encoding(Encoding::UTF_8)
    rescue ArgumentError
      nil
    end

    # Readable and tamper-proof only by us: AES-256-GCM (see
    # Facet.encrypt_message). nil if absent, forged or expired.
    #: (String) -> String?
    def encrypted_get(name)
      raw = self[name]
      return nil if raw.nil? || raw.empty?
      plain = Facet.decrypt_message(raw, "cookie:" + name)
      return nil if plain.nil?
      pair = Facet.unwrap_value(plain)
      pair.nil? ? nil : pair[0]
    end

    def encrypted_set(name, value, expires_in: nil, httponly: true, secure: false, same_site: "Lax", path: "/")
      exp = expires_in.nil? ? 0 : Time.now.to_i + expires_in.to_i
      set(name, Facet.encrypt_message(Facet.wrap_value(value.to_s, exp), "cookie:" + name),
          expires_in: expires_in, httponly: httponly, secure: secure, same_site: same_site, path: path)
    end

    # cookies.signed[:user_id] = 5 / cookies.signed[:user_id]
    def signed
      SignedCookieJar.new(self)
    end

    # cookies.encrypted[:token] = "..." / cookies.encrypted[:token]
    def encrypted
      EncryptedCookieJar.new(self)
    end

    def signed_set(name, value, **opts)
      if RailsCompat.enabled?
        exp = opts[:expires_in]
        set(name, RailsCompat.sign_cookie(name, value, exp.nil? ? 0 : exp.to_i), **opts)
        return
      end
      data = Base64.urlsafe_encode64(value, padding: false)
      set(name, data + "--" + Cookies.signed_mac(Facet.secret, name, data), **opts)
    end

    # A cookie value as it goes on the wire: bytes outside the cookie-octet
    # set (and "%") percent-encoded. Session and signed values never need
    # it, so a byte scan answers them as they are, with no regexp run.
    def self.escape(v)
      return v if v.is_a?(String) && Cookies.cookie_safe?(v)
      Cookies.escape_bytes(v)
    end

    # Printable ASCII but space " # $ % & , ; \ (in escape_bytes' class,
    # "#$&" interpolates $& instead of listing # $ &, so those three are
    # encoded there: left to it here, as before).
    #: (String) -> bool
    def self.cookie_safe?(v)
      n = v.bytesize
      i = 0
      while i < n
        c = v.getbyte(i).to_i
        return false if c < 33 || c > 126 || c == 34 || c == 35 || c == 36 || c == 37 || c == 38 || c == 44 || c == 59 || c == 92
        i += 1
      end
      true
    end

    def self.escape_bytes(v)
      v.gsub(/[^A-Za-z0-9!#$&'()*+\-.\/:<=>?@\[\]^_`{|}~]/) { |c| c.bytes.map { |b| "%%%02X" % b }.join }
    end
  end

  class SignedCookieJar
    # @rbs @cookies: Facet::Cookies

    #: (Facet::Cookies) -> void
    def initialize(cookies)
      @cookies = cookies
    end

    def [](name)
      @cookies.signed_get(name.to_s)
    end

    def []=(name, value)
      @cookies.signed_set(name.to_s, value.to_s)
    end

    def set(name, value, expires_in: nil, httponly: true, secure: false, same_site: "Lax", path: "/")
      @cookies.signed_set(name.to_s, value.to_s, expires_in: expires_in, httponly: httponly, secure: secure,
                                                 same_site: same_site, path: path)
    end

    def delete(name)
      @cookies.delete(name)
    end
  end

  class EncryptedCookieJar
    # @rbs @cookies: Facet::Cookies

    #: (Facet::Cookies) -> void
    def initialize(cookies)
      @cookies = cookies
    end

    def [](name)
      @cookies.encrypted_get(name.to_s)
    end

    def []=(name, value)
      @cookies.encrypted_set(name.to_s, value.to_s)
    end

    # cookies.encrypted.set(:remember, token, expires_in: 30 * 86400)
    def set(name, value, expires_in: nil, httponly: true, secure: false, same_site: "Lax", path: "/")
      @cookies.encrypted_set(name.to_s, value.to_s, expires_in: expires_in, httponly: httponly, secure: secure,
                                                    same_site: same_site, path: path)
    end

    def delete(name)
      @cookies.delete(name)
    end
  end

  # Session cookie settings (call at boot, e.g. in config/app.rb):
  #   Facet.session_options expire_after: 14 * 86400, secure: true, same_site: "Strict"
  # expire_after (FACET_SESSION_EXPIRE_AFTER seconds) is a sliding expiry,
  # enforced inside the encrypted cookie as well as by Max-Age.
  $facet_session_expire_after = ENV["FACET_SESSION_EXPIRE_AFTER"].to_i
  $facet_session_secure = ENV["FACET_SESSION_SECURE"] == "1" || ENV["FACET_FORCE_SSL"] == "1"
  $facet_session_same_site = "Lax"

  def self.session_options(expire_after: nil, secure: nil, same_site: nil)
    $facet_session_expire_after = expire_after.to_i unless expire_after.nil?
    $facet_session_secure = secure == true unless secure.nil?
    $facet_session_same_site = same_site.to_s unless same_site.nil?
    nil
  end

  # session[:user_id] = 5 -- stored in an encrypted cookie (AES-256-GCM),
  # values as Strings. (The pre-encryption signed format is no longer read:
  # its MAC bound no cookie name.)
  class Session
    COOKIE = "_facet_session"

    def initialize(cookies)
      @cookies = cookies
      @data = nil
      @dirty = false
    end

    def data
      d = @data
      return d if d
      d = Params.table
      raw = nil
      cookie = @cookies[COOKIE]
      if cookie && !cookie.empty?
        plain = Facet.decrypt_message(cookie, "cookie:" + COOKIE)
        if plain
          @dirty = true if $facet_decrypted_with_fallback # re-encrypt under the new secret
          pair = Facet.unwrap_value(plain)
          if pair
            raw = pair[0]
            ea = $facet_session_expire_after
            # Sliding expiry: refresh the cookie once a minute at most.
            @dirty = true if ea > 0 && pair[1].to_i - Time.now.to_i < ea - 60
          end
        end
      end
      if raw
        begin
          parsed = JSON.parse(raw)
          parsed.each { |k, v| d[k.to_s] = v.to_s } if parsed.is_a?(Hash)
        rescue JSON::ParserError
          nil
        end
      end
      @data = d
      d
    end

    def [](k)
      data[Params.key_s(k)]
    end

    def []=(k, v)
      @dirty = true
      if v.nil?
        data.delete(Params.key_s(k))
      else
        data[Params.key_s(k)] = v.to_s
      end
    end

    def delete(k)
      @dirty = true
      data.delete(Params.key_s(k))
    end

    def key?(k);   data.key?(Params.key_s(k)); end
    def to_h;      data; end

    def clear
      @dirty = true
      @data = Params.table
    end

    def dirty?; @dirty; end

    def commit
      return unless @dirty
      ea = $facet_session_expire_after
      @cookies.encrypted_set(COOKIE, JSON.generate(data), expires_in: ea > 0 ? ea : nil, httponly: true,
                                                          secure: $facet_session_secure, same_site: $facet_session_same_site)
    end
  end

  # flash[:notice] = "Saved" survives exactly one redirect.
  class Flash
    # @rbs @session: Facet::Session

    #: (Facet::Session) -> void
    def initialize(session)
      @session = session
      @now = nil
      @next = nil
    end

    def now_table
      n = @now
      return n if n
      n = Params.table
      raw = @session["_flash"]
      if raw
        begin
          JSON.parse(raw).each { |k, v| n[k.to_s] = v.to_s }
        rescue JSON::ParserError
          nil
        end
        @session.delete("_flash")
      end
      @now = n
      n
    end

    def [](k)
      now_table[Params.key_s(k)] || (@next ? @next[Params.key_s(k)] : nil)
    end

    def []=(k, v)
      now_table
      (@next ||= Params.table)[Params.key_s(k)] = v.to_s
    end

    def each(&block)
      now_table.each(&block)
    end

    def any?
      !now_table.empty?
    end

    def notice;  self[:notice]; end
    def alert;   self[:alert]; end

    # flash.now[:notice] = "Saved": for this request only (a render, not a redirect).
    def now
      FlashNow.new(self)
    end

    def set_now(k, v)
      now_table[Params.key_s(k)] = v.to_s
    end

    def commit
      n = @next
      @session["_flash"] = JSON.generate(n) if n && !n.empty?
    end
  end

  class FlashNow
    #: (Facet::Flash) -> void
    def initialize(flash)
      @flash = flash
    end

    def []=(k, v)
      @flash.set_now(k, v)
    end

    def [](k)
      @flash[k]
    end
  end

  # ---- views ---------------------------------------------------------------------

  # Filled by the code `facet build` generates from app/views:
  #   VIEWS["posts/index"]          = :__v_posts_index      (def __v_posts_index(__o))
  #   LAYOUTS["application"]        = :__l_application      (def __l_application(__o, __content))
  #   PARTIALS["posts/post"]        = :__p_posts_post       (def __p_posts_post(__o, post))
  VIEWS = {}
  LAYOUTS = {}
  PARTIALS = {}
  LAYOUT_DECLS = {}
  CSRF_PROTECTED = {}
  NAMED_ROUTES = {}

  class Asset
    attr_reader :content_type, :etag
    # Cache-Control for this file ("" = the default: immutable for a
    # fingerprinted name, an hour otherwise); "no-cache" for a frontend's
    # index.html, which names the hashed files of the current build.
    attr_accessor :cache_control #: String
    # @rbs @body: String?
    # @rbs @blob: Integer
    # @rbs @gz_blob: Integer
    # @rbs @gz: String?

    def initialize(content_type, body, blob = -1, etag = "")
      @content_type = content_type
      @body = body
      @blob = blob
      @etag = etag.empty? ? "\"" + Digest::SHA256.hexdigest(body.to_s)[0, 16] + "\"" : etag
      @cache_control = ""
      @gz_blob = -1
      @gz = nil
    end

    # A gzip copy compressed by `facet build` (embedded as a blob), served
    # to clients that accept gzip.
    #: (Integer) -> void
    def gzip_blob=(i)
      @gz_blob = i
    end

    #: () -> bool
    def gzip?
      @gz_blob >= 0
    end

    #: () -> String
    def gzip_body
      g = @gz
      return g if g
      l = $facet_asset_loader
      g = l.nil? ? "" : l.call(@gz_blob).to_s
      @gz = g
      g
    end

    # The gzip representation's validator (a strong ETag names one encoding).
    #: () -> String
    def gzip_etag
      @etag[0, @etag.size - 1].to_s + "-gz\""
    end

    # The bytes; a blob embedded with .incbin is copied out on first use.
    #: () -> String
    def body
      b = @body
      return b if b
      l = $facet_asset_loader
      b = l.nil? ? "" : l.call(@blob).to_s
      b = b.dup.force_encoding(Encoding::UTF_8) unless b.encoding == Encoding::UTF_8
      @body = b
      b
    end
  end

  # Embedded public/ files: the build compiles them into the binary.
  ASSETS = {}
  $facet_asset_loader = nil

  def self.asset(path, content_type, body)
    ASSETS[path] = Asset.new(content_type, body)
  end

  # A file embedded as a blob (cli: asset_blobs_code), read when first served.
  def self.asset_blob(path, content_type, index, etag)
    ASSETS[path] = Asset.new(content_type, nil, index, etag)
  end

  # The gzip copy of an embedded file (cli: compile_frontend).
  #: (String, Integer) -> void
  def self.asset_gzip(path, index)
    a = ASSETS[path]
    a.gzip_blob = index if a
  end

  #: (String, String) -> void
  def self.asset_cache_control(path, value)
    a = ASSETS[path]
    a.cache_control = value if a
  end

  # The blob reader `facet build` generates.
  def self.asset_loader(&block)
    $facet_asset_loader = block
    nil
  end

  # ---- cache -----------------------------------------------------------------------

  # Per-process memory cache with expiry and a size bound.
  class MemoryCache
    def initialize(max_entries = 10_000)
      @max = max_entries
      @data = {}
      @expires = {}
    end

    def read(key)
      Facet.synchronize do
        k = key.to_s
        exp = @expires[k]
        if exp && exp > 0 && exp < Time.now.to_f
          @data.delete(k)
          @expires.delete(k)
          return nil
        end
        @data[k]
      end
    end

    def write(key, value, expires_in: nil)
      Facet.synchronize do
        k = key.to_s
        if @data.size >= @max && !@data.key?(k)
          oldest = @data.keys.first
          @data.delete(oldest)
          @expires.delete(oldest)
        end
        @data[k] = value
        @expires[k] = expires_in ? Time.now.to_f + expires_in.to_f : 0.0
      end
      value
    end

    def fetch(key, expires_in: nil)
      v = read(key)
      Telemetry.cache_event(key.to_s, !v.nil?) if $facet_telemetry # telemetry hook: hit/miss
      return v unless v.nil?
      write(key, yield, expires_in: expires_in)
    end

    def delete(key)
      Facet.synchronize { @data.delete(key.to_s); @expires.delete(key.to_s) }
    end

    def clear
      Facet.synchronize { @data.clear; @expires.clear }
    end
  end

  CACHE = MemoryCache.new

  def self.cache
    CACHE
  end
end

require_relative "signed_urls"
