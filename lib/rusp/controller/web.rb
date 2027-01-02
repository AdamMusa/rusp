# The browser-facing half of Rusp: cookies, signed sessions, flash, CSRF
# protection, view rendering (templates compiled to Ruby at build time by
# `rusp build`), helpers, a form builder, named-route helpers, embedded
# static assets and a cache.
require_relative "../crypto/secure_random"
require_relative "../crypto/base64"
require_relative "../crypto/digest"

module Rusp
  class InvalidAuthenticityToken < Error; end

  # Rusp::Record's class-level helpers live here so views and forms work
  # in apps that do not load the ORM (rusp/record reopens this class).
  class Record
    # "Admin::BlogPost" -> "admin/blog_post": an "_" before each capital
    # that follows a lowercase letter or digit (the regexp
    # /([a-z\d])([A-Z])/, as one byte scan), "::" -> "/".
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
      Rusp.synchronize { HUMANIZED[s] = h.dup } if HUMANIZED.size < 512
      h
    end

    HUMANIZED = Params.table

    def self.truthy?(v)
      !(v.nil? || v == false || v == 0 || v == "0" || v == "" || v == "false" || v == "f" || v == "off")
    end

    def self.blank?(v)
      v.nil? || (v.is_a?(String) && v.strip.empty?) || v == false
    end

    # has_one_attached :avatar / has_many_attached :photos (rusp/storage).
    # The declaration is recorded here; `rusp build` reads the models and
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
    def html_safe;   self; end
    def +(other);    SafeString.new(@s + Rusp.out(other)); end
    def empty?;      @s.empty?; end
    def inspect;     @s.inspect; end
  end

  def self.raw(s)
    SafeString.new(s.to_s)
  end

  # The output buffer of the template being rendered, as far as a helper's
  # capture needs it: a template sets it before it calls a helper with a
  # block (rusp build writes that line).
  $rusp_view_out = nil #: String?

  # capture(&block): what the block writes into the page
  # (taken back out of the buffer) or, if it writes nothing, the String it
  # answers, escaped unless it is safe.
  #: (Proc, Array[untyped]) -> Rusp::SafeString
  def self.capture(blk, args)
    buf = $rusp_view_out
    mark = buf.nil? ? 0 : buf.bytesize
    r = blk.call(*args)
    if buf && buf.bytesize > mark
      written = buf.byteslice(mark, buf.bytesize - mark).to_s
      buf.replace(buf.byteslice(0, mark).to_s)
      return SafeString.new(written)
    end
    return r if r.is_a?(SafeString)
    SafeString.new(r.nil? ? "" : Rusp.escape_html(r.to_s))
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

  # The secret every key is derived from: SECRET_KEY_BASE (or RUSP_SECRET),
  # else credentials[:secret_key_base]. Without one, a well-known value is
  # used only under RUSP_ENV=test; development keeps a random secret in
  # tmp/development_secret.txt. Every other environment -- an unset
  # RUSP_ENV included -- refuses to serve without one (Rusp.run,
  # secret_missing?), unless SECRET_KEY_BASE_DUMMY=1 asks for a random
  # secret made once per boot in the master, so no deployment ever signs
  # with a public key or loses its sessions at a restart unawares. See
  # docs/security.md.
  def self.secret
    s = ENV["SECRET_KEY_BASE"] || ENV["RUSP_SECRET"]
    return s if s && !s.empty?
    d = $rusp_dev_secret
    return d if d
    d = Rusp.fallback_secret
    $rusp_dev_secret = d
    d
  end

  # Redefined by rusp/credentials (credentials[:secret_key_base]).
  #: () -> String
  def self.credentials_secret_key_base
    ""
  end

  # Redefined by rusp/credentials (config.require_master_key).
  #: () -> void
  def self.credentials_boot_check
    nil
  end

  #: () -> String
  def self.fallback_secret
    c = Rusp.credentials_secret_key_base
    return c unless c.empty?
    env = ENV["RUSP_ENV"].to_s
    return "rusp-test-secret-not-for-production" if env == "test"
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

  # No secret for an environment other than development and test: neither
  # SECRET_KEY_BASE (RUSP_SECRET) nor credentials[:secret_key_base], and
  # no SECRET_KEY_BASE_DUMMY=1. Rusp.run refuses to start then.
  #: () -> bool
  def self.secret_missing?
    s = ENV["SECRET_KEY_BASE"] || ENV["RUSP_SECRET"]
    return false if s && !s.empty?
    env = ENV["RUSP_ENV"].to_s
    return false if env == "development" || env == "test" || ENV["SECRET_KEY_BASE_DUMMY"] == "1"
    Rusp.credentials_secret_key_base.empty?
  end

  # At boot, before any worker forks: settles the secret once (so every
  # worker shares it) and says when there is none.
  def self.check_secret
    w = secret_warning
    Rusp.log(w) unless w.empty?
    Rusp.secret
    nil
  end

  # What check_secret warns about ("" when the secret is fine).
  #: () -> String
  def self.secret_warning
    s = ENV["SECRET_KEY_BASE"] || ENV["RUSP_SECRET"]
    env = ENV["RUSP_ENV"].to_s
    if s.nil? || s.empty?
      if Rusp.credentials_secret_key_base.empty? && env != "development" && env != "test"
        # (SECRET_KEY_BASE_DUMMY=1, for CI and benchmarks: the random secret
        # is meant; a db: command still says so)
        if ENV["SECRET_KEY_BASE_DUMMY"] != "1" || ARGV.any? { |a| a.to_s.start_with?("db:") }
          return "WARNING: SECRET_KEY_BASE is not set; using a random secret for this boot " \
                 "(sessions, signed cookies and tokens will not survive a restart). Set SECRET_KEY_BASE."
        end
      end
    elsif s.bytesize < 32
      return "WARNING: SECRET_KEY_BASE is shorter than 32 bytes; use 64 random hex characters (openssl rand -hex 64)"
    end
    ""
  end

  # ---- message encryption (encrypted cookies, the session) -----------------------
  #
  # AES-256-GCM (Rusp::Crypto) with a key derived from SECRET_KEY_BASE by
  # HKDF-SHA256 (cached per process). Each message has a fresh 96-bit IV;
  # the purpose (the cookie's name) is bound as associated data, so a value
  # cannot be moved to another cookie. Old secrets in
  # SECRET_KEY_BASE_FALLBACKS (comma-separated) still decrypt and verify,
  # so a secret can be rotated without logging everyone out.

  KEY_CACHE = Params.table
  $rusp_decrypted_with_fallback = false

  # The current secret first, then the fallbacks.
  #: () -> Array[String]
  def self.secrets
    list = [Rusp.secret]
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
    k = Crypto.hkdf(secret, "rusp key derivation", purpose, 32)
    Rusp.synchronize { KEY_CACHE[ck] = k }
    k
  end

  ENCRYPTED_COOKIE_SALT = "authenticated encrypted cookie"

  # -> "ciphertext.iv.tag", each URL-safe Base64 ("." is outside that
  # alphabet; "--" is not a safe separator, since Base64url uses "-").
  #: (String, String) -> String
  def self.encrypt_message(plain, purpose)
    key = Rusp.derive_key(Rusp.secret, ENCRYPTED_COOKIE_SALT)
    iv = SecureRandom.random_bytes(12).b
    sealed = Crypto.seal(key, iv, purpose, plain.b)
    n = sealed.bytesize - 16
    Base64.urlsafe_encode64(sealed.byteslice(0, n).to_s, padding: false) + "." +
      Base64.urlsafe_encode64(iv, padding: false) + "." +
      Base64.urlsafe_encode64(sealed.byteslice(n, 16).to_s, padding: false)
  end

  # The plaintext (UTF-8), or nil if the message was not made by us under
  # this purpose. $rusp_decrypted_with_fallback says whether an old secret
  # was needed (callers then re-encrypt under the current one).
  #: (String, String) -> String?
  def self.decrypt_message(msg, purpose)
    $rusp_decrypted_with_fallback = false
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
    Rusp.secrets.each_with_index do |sec, i|
      plain = Crypto.open(Rusp.derive_key(sec, ENCRYPTED_COOKIE_SALT), iv, purpose, sealed)
      next if plain.nil?
      $rusp_decrypted_with_fallback = i > 0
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
        # The first of several with one name wins: browsers send the most
        # specific (longest path) first. The last one used to win,
        # so a cookie set later for the same path by a sibling subdomain
        # (Domain=.example.com) replaced the session: fixation by cookie
        # tossing.
        j[k] = v unless j.key?(k)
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
    # secret for this purpose and the cookie's name bound into the MAC
    # (cookie metadata): a value signed for one cookie -- perhaps one
    # holding user input -- is not valid under another name. Old secrets
    # (SECRET_KEY_BASE_FALLBACKS) still verify.
    #: (String, String, String) -> String
    def self.signed_mac(secret, name, data)
      Rusp.hmac_sha256_hex(Rusp.derive_key(secret, "signed cookie"), name + "=" + data)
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
      Rusp.secrets.each do |sec|
        ok = true if !ok && Rusp.secure_compare(mac, Cookies.signed_mac(sec, name, data))
      end
      return nil unless ok
      Base64.urlsafe_decode64(data).force_encoding(Encoding::UTF_8)
    rescue ArgumentError
      nil
    end

    # Readable and tamper-proof only by us: AES-256-GCM (see
    # Rusp.encrypt_message). nil if absent, forged or expired.
    #: (String) -> String?
    def encrypted_get(name)
      raw = self[name]
      return nil if raw.nil? || raw.empty?
      plain = Rusp.decrypt_message(raw, "cookie:" + name)
      return nil if plain.nil?
      pair = Rusp.unwrap_value(plain)
      pair.nil? ? nil : pair[0]
    end

    def encrypted_set(name, value, expires_in: nil, httponly: true, secure: false, same_site: "Lax", path: "/")
      exp = expires_in.nil? ? 0 : Time.now.to_i + expires_in.to_i
      set(name, Rusp.encrypt_message(Rusp.wrap_value(value.to_s, exp), "cookie:" + name),
          expires_in: expires_in, httponly: httponly, secure: secure, same_site: same_site, path: path)
    end

    # cookies.signed[:user_id] = 5 / cookies.signed[:user_id]
    def signed
      SignedCookieJar.new(self, nil)
    end

    # cookies.encrypted[:token] = "..." / cookies.encrypted[:token]
    def encrypted
      EncryptedCookieJar.new(self, nil)
    end

    # cookies.permanent[:theme] = "dark", cookies.signed.permanent[:id] = 5,
    # cookies.permanent.signed[...]: set to expire in 20 years.
    def permanent
      PermanentCookieJar.new(self)
    end

    # Twenty years, in seconds: what a permanent cookie's Max-Age is.
    PERMANENT = 20 * 365 * 86400

    # A jar's `[]=`: a plain value, or the Hash form, { value: x,
    # expires_in: s, expires: a Time, httponly: b, secure: b, same_site:
    # :lax, path: "/" }; kind "plain", "signed" or "encrypted"; expires
    # (seconds) the jar's own (a permanent jar's), nil for a session cookie.
    #: (String, String, untyped, Integer?) -> void
    def jar_set(kind, name, opts, expires)
      value = opts.to_s
      exp = expires
      httponly = true
      secure = false
      same_site = "Lax"
      path = "/"
      if opts.is_a?(Hash)
        value = opts[:value].to_s
        exp = opts[:expires_in].to_i if opts.key?(:expires_in)
        t = opts[:expires]
        exp = t.to_i - Time.now.to_i if t.is_a?(Time)
        httponly = opts[:httponly] != false
        secure = opts[:secure] == true
        same_site = (opts[:same_site] || "Lax").to_s.capitalize
        path = (opts[:path] || "/").to_s
      end
      if kind == "signed"
        signed_set(name, value, expires_in: exp, httponly: httponly, secure: secure, same_site: same_site, path: path)
      elsif kind == "encrypted"
        encrypted_set(name, value, expires_in: exp, httponly: httponly, secure: secure, same_site: same_site, path: path)
      else
        set(name, value, expires_in: exp, httponly: httponly, secure: secure, same_site: same_site, path: path)
      end
    end

    def signed_set(name, value, **opts)
      exp = opts[:expires_in]
      set(name, Cookies.signed_value(name, value, exp.nil? ? 0 : exp.to_i), **opts)
    end

    # A signed cookie's value: value--HMAC (see signed_mac), or
    # RailsCompat's format when it is on.
    #: (String, String, ?Integer) -> String
    def self.signed_value(name, value, expires_in = 0)
      return RailsCompat.sign_cookie(name, value, expires_in) if RailsCompat.enabled?
      data = Base64.urlsafe_encode64(value, padding: false)
      data + "--" + Cookies.signed_mac(Rusp.secret, name, data)
    end

    # A cookie value as it goes on the wire: bytes outside the cookie-octet
    # set (and "%") percent-encoded. Session and signed values never need
    # it, so a byte scan answers them as they are, with no regexp run.
    def self.escape(v)
      return v if v.is_a?(String) && Cookies.cookie_safe?(v)
      Cookies.escape_bytes(v)
    end

    # Printable ASCII but space " # $ % & , ; \ (escape_bytes encodes
    # # $ & as well).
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

    # (# $ & are encoded too, as they always were: the class used to read
    # "!#$&'", whose "#$&" interpolated $& -- a pattern compiled again on
    # every call, never freed -- and so left those three out)
    def self.escape_bytes(v)
      v.gsub(/[^A-Za-z0-9!'()*+\-.\/:<=>?@\[\]^_`{|}~]/) { |c| c.bytes.map { |b| "%%%02X" % b }.join }
    end
  end

  class SignedCookieJar
    # @rbs @cookies: Rusp::Cookies
    # @rbs @expires: Integer?

    #: (Rusp::Cookies, Integer?) -> void
    def initialize(cookies, expires = nil)
      @cookies = cookies
      @expires = expires
    end

    def [](name)
      @cookies.signed_get(name.to_s)
    end

    # cookies.signed[:id] = 5, or the Hash form: { value: 5, httponly: true, same_site: :lax }
    def []=(name, value)
      @cookies.jar_set("signed", name.to_s, value, @expires)
    end

    # cookies.signed.permanent[:id] = 5
    def permanent
      SignedCookieJar.new(@cookies, Cookies::PERMANENT)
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
    # @rbs @cookies: Rusp::Cookies
    # @rbs @expires: Integer?

    #: (Rusp::Cookies, Integer?) -> void
    def initialize(cookies, expires = nil)
      @cookies = cookies
      @expires = expires
    end

    def [](name)
      @cookies.encrypted_get(name.to_s)
    end

    # cookies.encrypted[:token] = "...", or the Hash form (see SignedCookieJar#[]=)
    def []=(name, value)
      @cookies.jar_set("encrypted", name.to_s, value, @expires)
    end

    # cookies.encrypted.permanent[:token] = "..."
    def permanent
      EncryptedCookieJar.new(@cookies, Cookies::PERMANENT)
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

  # cookies.permanent: cookies set to expire in 20 years.
  class PermanentCookieJar
    # @rbs @cookies: Rusp::Cookies

    #: (Rusp::Cookies) -> void
    def initialize(cookies)
      @cookies = cookies
    end

    def [](name)
      @cookies[name]
    end

    def []=(name, value)
      @cookies.jar_set("plain", name.to_s, value, Cookies::PERMANENT)
    end

    def signed
      SignedCookieJar.new(@cookies, Cookies::PERMANENT)
    end

    def encrypted
      EncryptedCookieJar.new(@cookies, Cookies::PERMANENT)
    end

    def delete(name)
      @cookies.delete(name)
    end
  end

  # Session cookie settings (call at boot, e.g. in config/app.rb):
  #   Rusp.session_options expire_after: 14 * 86400, secure: true, same_site: "Strict"
  # expire_after (RUSP_SESSION_EXPIRE_AFTER seconds) is a sliding expiry,
  # enforced inside the encrypted cookie as well as by Max-Age.
  $rusp_session_expire_after = ENV["RUSP_SESSION_EXPIRE_AFTER"].to_i
  $rusp_session_secure = ENV["RUSP_SESSION_SECURE"] == "1" || ENV["RUSP_FORCE_SSL"] == "1"
  $rusp_session_same_site = "Lax"

  def self.session_options(expire_after: nil, secure: nil, same_site: nil)
    $rusp_session_expire_after = expire_after.to_i unless expire_after.nil?
    $rusp_session_secure = secure == true unless secure.nil?
    $rusp_session_same_site = same_site.to_s unless same_site.nil?
    nil
  end

  # session[:user_id] = 5 -- stored in an encrypted cookie (AES-256-GCM),
  # values as Strings. (The pre-encryption signed format is no longer read:
  # its MAC bound no cookie name.)
  class Session
    COOKIE = "_rusp_session"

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
        plain = Rusp.decrypt_message(cookie, "cookie:" + COOKIE)
        if plain
          @dirty = true if $rusp_decrypted_with_fallback # re-encrypt under the new secret
          pair = Rusp.unwrap_value(plain)
          if pair
            raw = pair[0]
            ea = $rusp_session_expire_after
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

    # A Hash or an Array kept in the session comes back as one (with String
    # keys): it is stored as JSON after this mark.
    JSON_MARK = "\u0000json:"

    def [](k)
      v = data[Params.key_s(k)]
      return v if v.nil? || !v.start_with?(JSON_MARK)
      JSON.parse(v.byteslice(JSON_MARK.bytesize, v.bytesize - JSON_MARK.bytesize).to_s)
    end

    # The stored text of a key, never decoded (the framework's own keys).
    #: (untyped) -> String?
    def raw(k)
      data[Params.key_s(k)]
    end

    def []=(k, v)
      @dirty = true
      if v.nil?
        data.delete(Params.key_s(k))
      elsif v.is_a?(Hash) || v.is_a?(Array)
        data[Params.key_s(k)] = JSON_MARK + JSON.generate(v)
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
      ea = $rusp_session_expire_after
      @cookies.encrypted_set(COOKIE, JSON.generate(data), expires_in: ea > 0 ? ea : nil, httponly: true,
                                                          secure: $rusp_session_secure, same_site: $rusp_session_same_site)
    end
  end

  # flash[:notice] = "Saved" survives exactly one redirect.
  class Flash
    # @rbs @session: Rusp::Session

    #: (Rusp::Session) -> void
    def initialize(session)
      @session = session
      @now = nil
      @next = nil
    end

    def now_table
      n = @now
      return n if n
      n = Params.table
      raw = @session.raw("_flash")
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
    #: (Rusp::Flash) -> void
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

  # Filled by the code `rusp build` generates from app/views:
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

    # A gzip copy compressed by `rusp build` (embedded as a blob), served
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
      l = $rusp_asset_loader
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
      l = $rusp_asset_loader
      b = l.nil? ? "" : l.call(@blob).to_s
      b = b.dup.force_encoding(Encoding::UTF_8) unless b.encoding == Encoding::UTF_8
      @body = b
      b
    end
  end

  # Embedded public/ files: the build compiles them into the binary.
  ASSETS = {}
  $rusp_asset_loader = nil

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

  # The blob reader `rusp build` generates.
  def self.asset_loader(&block)
    $rusp_asset_loader = block
    nil
  end

  # ---- cache -----------------------------------------------------------------------

  # Which entries of the memory store are still current, shared by every
  # worker: a table mapped before the workers fork, one generation counter
  # per slot (a key's slot comes from its hash) and one for `clear`. An
  # entry records the generation of its slot when it was filled; an explicit
  # write, delete or clear in any worker moves the counter, so every other
  # worker's copy reads as a miss instead of an old value. Two keys in one
  # slot only cost each other a miss. Reading it is one load; nothing is
  # allocated.
  module CacheGenerations
    ffi_source <<-C
      #include <stdint.h>
      #include <stdio.h>
      #define RUSP_CG_SLOTS 65536
      void *rusp_shared_map(const char *tag, size_t n, int *fresh); /* native.rb */
      intptr_t rusp_cg_create(void) {
        static int made; /* one table per cache store, in the order they are made */
        char tag[24];
        snprintf(tag, sizeof tag, "cg%d", made++);
        return (intptr_t)(intptr_t)rusp_shared_map(tag, sizeof(uint64_t) * (RUSP_CG_SLOTS + 1), NULL);
      }
      /* The generation of the key whose hash is h: its slot's plus clear's
         (both only grow, so the sum moves whenever either does). */
      intptr_t rusp_cg_get(intptr_t base, intptr_t h) {
        if (!base) return 0;
        uint64_t *t = (uint64_t *)(intptr_t)base;
        return (intptr_t)(__atomic_load_n(&t[0], __ATOMIC_ACQUIRE) + __atomic_load_n(&t[1 + ((uint64_t)h & (RUSP_CG_SLOTS - 1))], __ATOMIC_ACQUIRE));
      }
      /* Moves the slot of the key whose hash is h (any value, negative too). */
      intptr_t rusp_cg_bump(intptr_t base, intptr_t h) {
        if (!base) return 0;
        uint64_t *t = (uint64_t *)(intptr_t)base;
        __atomic_add_fetch(&t[1 + ((uint64_t)h & (RUSP_CG_SLOTS - 1))], 1, __ATOMIC_ACQ_REL);
        return 0;
      }
      /* Moves every key's generation (clear). */
      intptr_t rusp_cg_clear(intptr_t base) {
        if (!base) return 0;
        __atomic_add_fetch(&((uint64_t *)(intptr_t)base)[0], 1, __ATOMIC_ACQ_REL);
        return 0;
      }
    C
    ffi_func :rusp_cg_create, [], :long
    ffi_func :rusp_cg_get, [:long, :long], :long
    ffi_func :rusp_cg_bump, [:long, :long], :long
    ffi_func :rusp_cg_clear, [:long], :long
  end

  # One value of the memory store.
  class MemoryEntry
    attr_accessor :value, :version, :expires_ms, :gen, :bytes

    #: (untyped, String, Integer, Integer, Integer) -> void
    def initialize(value, version, expires_ms, gen, bytes)
      @value = value
      @version = version
      @expires_ms = expires_ms
      @gen = gen
      @bytes = bytes
    end
  end

  # The memory store (Rusp.cache unless config/app.rb names another): each
  # worker keeps its own values, bounded in bytes (RUSP_CACHE_MB, default 32
  # per process; the least recently used go first). With the generation
  # table (Rusp.cache_share, generated by `rusp build` for an app that
  # caches), an explicit write, delete or clear in one worker makes the
  # others miss that key; a fetch that fills a miss does not, since every
  # worker computes the same value for the same key.
  class MemoryCache
    # @rbs @data: Hash[String, Rusp::MemoryEntry]

    def initialize(max_bytes = -1)
      @data = MemoryCache.entry_table
      @bytes = 0
      @budget = max_bytes
      @gens = 0
    end

    #: () -> Hash[String, Rusp::MemoryEntry]
    def self.entry_table
      {}
    end

    # A fresh key => any value table (what the *_multi methods answer).
    #: () -> Hash[String, untyped]
    def self.value_table
      h = { "" => nil }
      h.delete("")
      h
    end

    # Maps the generation table: in the master, before the workers fork.
    def share
      @gens = CacheGenerations.rusp_cg_create if @gens == 0
      nil
    end

    def shared?
      @gens != 0
    end

    #: () -> Integer
    def budget
      b = @budget
      return b if b >= 0
      e = ENV["RUSP_CACHE_MB"].to_s
      b = e.empty? ? 32 * 1024 * 1024 : (e.to_f * 1024 * 1024).to_i
      @budget = b
      b
    end

    #: () -> Integer
    def bytes
      @bytes
    end

    #: () -> Integer
    def entry_count
      @data.size
    end

    #: (String) -> Integer
    def gen_of(k)
      g = @gens
      g == 0 ? 0 : CacheGenerations.rusp_cg_get(g, k.hash)
    end

    # The live entry for k, moved to the recent end; nil when missing,
    # expired, or replaced by another worker.
    #: (String) -> Rusp::MemoryEntry?
    def entry(k)
      e = @data[k]
      return nil if e.nil?
      if (e.expires_ms > 0 && e.expires_ms <= Native.rusp_now_ms) || (@gens != 0 && e.gen != gen_of(k))
        drop(k)
        return nil
      end
      @data.delete(k)
      @data[k] = e
      e
    end

    #: (String) -> void
    def drop(k)
      e = @data.delete(k)
      @bytes -= e.bytes if e
    end

    #: (untyped) -> Integer
    def self.expiry_ms(expires_in)
      return 0 if expires_in.nil?
      ms = (expires_in.to_f * 1000).to_i
      ms <= 0 ? 0 : Native.rusp_now_ms + ms
    end

    #: (String, untyped, untyped, untyped, Integer) -> void
    def store(k, value, expires_in, version, gen)
      drop(k)
      size = k.bytesize + (value.is_a?(String) ? value.bytesize : 64) + 96
      cap = budget
      return if size > cap
      if @bytes + size > cap
        victims = [k]
        victims.clear
        freed = 0
        @data.each do |ok, oe|
          break if @bytes - freed + size <= cap
          victims << ok
          freed += oe.bytes
        end
        victims.each { |ok| drop(ok) }
      end
      @data[k] = MemoryEntry.new(value, version.nil? ? "" : version.to_s, MemoryCache.expiry_ms(expires_in), gen, size)
      @bytes += size
    end

    def read(key, version: nil)
      e = entry(key.to_s)
      return nil if e.nil?
      return nil if !version.nil? && e.version != version.to_s
      e.value
    end

    def exist?(key, version: nil)
      e = entry(key.to_s)
      !e.nil? && (version.nil? || e.version == version.to_s)
    end

    def write(key, value, expires_in: nil, version: nil)
      k = key.to_s
      g = @gens
      CacheGenerations.rusp_cg_bump(g, k.hash) if g != 0
      store(k, value, expires_in, version, gen_of(k))
      value
    end

    # A miss filled by the caller (fragment caching): fill_mark before
    # computing, fill after. Unlike write, a fill moves no generation (every
    # worker computes the same value for the same key and version), and a
    # write elsewhere since the mark leaves the copy stale.
    #: (String) -> Integer
    def fill_mark(key)
      gen_of(key)
    end

    def fill(key, value, mark, expires_in: nil, version: nil)
      store(key.to_s, value, expires_in, version, mark)
      value
    end

    # The value for key (and version), or the block's, kept for next time
    # (nil too, unless skip_nil: true). force: true always runs the block.
    # race_condition_ttl: is accepted for the shared stores' sake; within a
    # worker one request runs at a time, so there is no race to cover.
    def fetch(key, expires_in: nil, version: nil, race_condition_ttl: nil, force: false, skip_nil: false)
      k = key.to_s
      unless force
        e = entry(k)
        if e && (version.nil? || e.version == version.to_s)
          Telemetry.cache_event(k, true) if $rusp_telemetry # telemetry hook: hit
          return e.value
        end
      end
      Telemetry.cache_event(k, false) if $rusp_telemetry # telemetry hook: miss
      g = gen_of(k) # (read first: a write elsewhere while computing leaves this copy stale)
      v = yield
      store(k, v, expires_in, version, g) unless v.nil? && skip_nil
      v
    end

    # The keys found, with their values.
    #: (*untyped) -> Hash[String, untyped]
    def read_multi(*keys)
      out = MemoryCache.value_table
      keys.each do |key|
        e = entry(key.to_s)
        out[key.to_s] = e.value if e
      end
      out
    end

    # The same with a version per key (collection caching).
    #: (Array[String], Array[String]) -> Hash[String, untyped]
    def read_multi_versioned(keys, versions)
      out = MemoryCache.value_table
      i = 0
      while i < keys.size
        k = keys[i]
        e = entry(k)
        out[k] = e.value if e && e.version == versions[i]
        i += 1
      end
      out
    end

    def write_multi(hash, expires_in: nil, version: nil)
      hash.each { |k, v| write(k, v, expires_in: expires_in, version: version) }
      nil
    end

    # Every key's value: the cached ones, and the block's for the others
    # (called with each missing key; the values are kept).
    #: (*untyped, ?expires_in: untyped, ?version: untyped) { (String) -> untyped } -> Hash[String, untyped]
    def fetch_multi(*keys, expires_in: nil, version: nil)
      out = MemoryCache.value_table
      keys.each do |key|
        k = key.to_s
        e = entry(k)
        if e && (version.nil? || e.version == version.to_s)
          out[k] = e.value
        else
          g = gen_of(k)
          v = yield(k)
          store(k, v, expires_in, version, g)
          out[k] = v
        end
      end
      out
    end

    def delete(key)
      k = key.to_s
      g = @gens
      CacheGenerations.rusp_cg_bump(g, k.hash) if g != 0
      drop(k)
      nil
    end

    def clear
      g = @gens
      CacheGenerations.rusp_cg_clear(g) if g != 0
      @data.clear
      @bytes = 0
      nil
    end

    # A counter of this worker's own (the memory store is per process; a
    # count shared by every worker needs :sqlite or :redis). Keeps the
    # expiry it was created with.
    def increment(key, by = 1, expires_in: nil)
      k = key.to_s
      e = entry(k)
      n = (e.nil? ? 0 : e.value.to_s.to_i) + by.to_i
      if e.nil?
        store(k, n, expires_in, nil, gen_of(k))
      else
        e.value = n
      end
      n
    end

    def decrement(key, by = 1, expires_in: nil)
      increment(key, -by.to_i, expires_in: expires_in)
    end
  end

  CACHE = MemoryCache.new

  def self.cache
    CACHE
  end

  # Maps the memory store's generation table (see CacheGenerations). `rusp
  # build` calls it in the master for an app that caches.
  def self.cache_share
    CACHE.share
  end
end

require_relative "signed_urls"
