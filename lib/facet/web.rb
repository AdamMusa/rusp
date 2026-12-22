# The browser-facing half of Facet: cookies, signed sessions, flash, CSRF
# protection, view rendering (templates compiled to Ruby at build time by
# `facet build`), helpers, a form builder, named-route helpers, embedded
# static assets and a cache.
require "securerandom"
require "base64"
require "digest"
require "monitor"

module Facet
  class InvalidAuthenticityToken < Error; end

  # Facet::Record's class-level helpers live here so views and forms work
  # in apps that do not load the ORM (facet/record reopens this class).
  class Record
    def self.underscore(s)
      s.gsub(/([a-z\d])([A-Z])/, "\\1_\\2").gsub("::", "/").downcase
    end

    def self.humanize(s)
      s.delete_suffix("_id").tr("_", " ").capitalize
    end

    def self.truthy?(v)
      !(v.nil? || v == false || v == 0 || v == "0" || v == "" || v == "false" || v == "f" || v == "off")
    end

    def self.blank?(v)
      v.nil? || (v.is_a?(String) && v.strip.empty?) || v == false
    end
  end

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

  # HMAC-SHA256 (RFC 2104) over Digest, so the core does not link OpenSSL.
  def self.hmac_sha256_hex(key, data)
    k = key.bytesize > 64 ? Digest::SHA256.digest(key) : key
    k = k + ("\0" * (64 - k.bytesize))
    ipad = +""
    opad = +""
    k.each_byte do |b|
      ipad << (b ^ 0x36).chr
      opad << (b ^ 0x5c).chr
    end
    Digest::SHA256.hexdigest(opad + Digest::SHA256.digest(ipad + data))
  end

  # Constant-time comparison for tokens and MACs.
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

  def self.secret
    s = ENV["SECRET_KEY_BASE"] || ENV["FACET_SECRET"]
    return s if s && !s.empty?
    $facet_dev_secret ||= ENV["FACET_ENV"] == "production" ? SecureRandom.hex(32) : "facet-development-secret-change-me"
  end

  # ---- cookies & sessions ------------------------------------------------------

  class Cookies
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
        eq = pair.index("=")
        next unless eq
        j[pair[0, eq].strip] = Params.unescape(pair[(eq + 1)..].to_s.strip)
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

    # Tamper-proof: value--HMAC(value).
    def signed_get(name)
      raw = self[name]
      return nil if raw.nil?
      sep = raw.rindex("--")
      return nil unless sep
      data = raw[0, sep]
      mac = raw[(sep + 2)..].to_s
      expect = Facet.hmac_sha256_hex(Facet.secret, data)
      return nil unless Facet.secure_compare(mac, expect)
      Base64.urlsafe_decode64(data)
    rescue ArgumentError
      nil
    end

    def signed_set(name, value, **opts)
      data = Base64.urlsafe_encode64(value, padding: false)
      set(name, data + "--" + Facet.hmac_sha256_hex(Facet.secret, data), **opts)
    end

    def self.escape(v)
      v.gsub(/[^A-Za-z0-9!#$&'()*+\-.\/:<=>?@\[\]^_`{|}~]/) { |c| c.bytes.map { |b| "%%%02X" % b }.join }
    end
  end

  # session[:user_id] = 5 -- stored in a signed cookie, values as Strings.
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
      raw = @cookies.signed_get(COOKIE)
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
      @cookies.signed_set(COOKIE, JSON.generate(data), httponly: true, same_site: "Lax") if @dirty
    end
  end

  # flash[:notice] = "Saved" survives exactly one redirect.
  class Flash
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

    def commit
      n = @next
      @session["_flash"] = JSON.generate(n) if n && !n.empty?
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
    attr_reader :content_type, :body, :etag
    def initialize(content_type, body)
      @content_type = content_type
      @body = body
      @etag = "\"" + Digest::SHA256.hexdigest(body)[0, 16] + "\""
    end
  end

  # Embedded public/ files: the build compiles them into the binary.
  ASSETS = {}

  def self.asset(path, content_type, body)
    ASSETS[path] = Asset.new(content_type, body)
  end

  # ---- form builder --------------------------------------------------------------

  class FormBuilder
    def initialize(view, object, scope)
      @view = view
      @object = object
      @scope = scope
    end

    def value_of(attr)
      o = @object
      return "" if o.nil?
      v = o.read_attribute(attr.to_s)
      v.nil? ? "" : v.to_s
    end

    def field_name(attr);  @scope.empty? ? attr.to_s : "#{@scope}[#{attr}]"; end
    def field_id(attr);    @scope.empty? ? attr.to_s : "#{@scope}_#{attr}"; end

    def label(attr, text = nil)
      Facet.raw("<label for=\"#{field_id(attr)}\">#{Facet.escape_html(text || Record.humanize(attr.to_s))}</label>")
    end

    def input(type, attr, opts = {})
      extra = opts.map { |k, v| " #{k}=\"#{Facet.escape_html(v.to_s)}\"" }.join
      val = type == "password" ? "" : value_of(attr)
      Facet.raw("<input type=\"#{type}\" id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\" value=\"#{Facet.escape_html(val)}\"#{extra}>")
    end

    def text_field(attr, **o);     input("text", attr, o); end
    def email_field(attr, **o);    input("email", attr, o); end
    def password_field(attr, **o); input("password", attr, o); end
    def number_field(attr, **o);   input("number", attr, o); end
    def hidden_field(attr, **o);   input("hidden", attr, o); end

    def text_area(attr, rows: 6)
      Facet.raw("<textarea id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\" rows=\"#{rows}\">#{Facet.escape_html(value_of(attr))}</textarea>")
    end

    def check_box(attr)
      checked = Record.truthy?(@object.nil? ? nil : @object.read_attribute(attr.to_s)) ? " checked" : ""
      Facet.raw("<input type=\"hidden\" name=\"#{field_name(attr)}\" value=\"0\">" \
                "<input type=\"checkbox\" id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\" value=\"1\"#{checked}>")
    end

    def select(attr, choices)
      cur = value_of(attr)
      opts = choices.map do |c|
        sel = c.to_s == cur ? " selected" : ""
        "<option value=\"#{Facet.escape_html(c.to_s)}\"#{sel}>#{Facet.escape_html(c.to_s)}</option>"
      end.join
      Facet.raw("<select id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\">#{opts}</select>")
    end

    def submit(text = nil)
      t = text || (@object && @object.persisted? ? "Update" : "Create") + (@object ? " " + @object.class.name.to_s : "")
      Facet.raw("<button type=\"submit\">#{Facet.escape_html(t)}</button>")
    end

    def errors
      o = @object
      return Facet.raw("") if o.nil? || o.errors.empty?
      items = o.errors.full_messages.map { |m| "<li>#{Facet.escape_html(m)}</li>" }.join
      Facet.raw("<div class=\"errors\"><ul>#{items}</ul></div>")
    end
  end

  # ---- cache -----------------------------------------------------------------------

  # Per-process memory cache with expiry and a size bound.
  class MemoryCache
    def initialize(max_entries = 10_000)
      @max = max_entries
      @data = {}
      @expires = {}
      @lock = Monitor.new
    end

    def read(key)
      @lock.synchronize do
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
      @lock.synchronize do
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
      return v unless v.nil?
      write(key, yield, expires_in: expires_in)
    end

    def delete(key)
      @lock.synchronize { @data.delete(key.to_s); @expires.delete(key.to_s) }
    end

    def clear
      @lock.synchronize { @data.clear; @expires.clear }
    end
  end

  CACHE = MemoryCache.new

  def self.cache
    CACHE
  end
end
