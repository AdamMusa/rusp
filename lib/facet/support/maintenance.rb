# Maintenance mode (Laravel's `php artisan down`):
#
#   bin/shop down --retry 60 --secret let-me-in --message "Back at 10:00" --allow /webhooks
#   bin/shop up
#   facet down / facet up            (the same, from the app's directory)
#
# `down` writes tmp/maintenance.json (FACET_MAINTENANCE_FILE names another
# file) next to the running server; every worker reads it once a second
# (from its event loop's housekeeping tick), so no request pays a file
# check. While it exists every request gets 503 Service Unavailable --
# public/503.html if the app has one, JSON for API clients -- with
# Retry-After, except:
#
#   * the health check path (/up), so load balancers keep the instance;
#   * paths under an --allow prefix (webhooks, a status page);
#   * browsers holding the bypass cookie: visiting /<secret> sets it.
module Facet
  class MaintenanceState
    attr_reader :retry_after #: Integer
    attr_reader :secret #: String
    attr_reader :message #: String
    attr_reader :allow #: Array[String]
    attr_reader :since #: Integer

    #: (Integer, String, String, Array[String], Integer) -> void
    def initialize(retry_after, secret, message, allow, since)
      @retry_after = retry_after
      @secret = secret
      @message = message
      @allow = allow
      @since = since
    end
  end

  module Maintenance
    COOKIE = "facet_maintenance"

    #: () -> String
    def self.path
      p = ENV["FACET_MAINTENANCE_FILE"]
      p.nil? || p.empty? ? "tmp/maintenance.json" : p
    end

    # The state in the file, or nil (no file, or a file that does not parse).
    #: () -> Facet::MaintenanceState?
    def self.read
      f = Maintenance.path
      return nil unless File.exist?(f)
      data = begin
        JSON.parse(File.read(f))
      rescue StandardError
        nil
      end
      allow = [""]
      allow.pop
      return MaintenanceState.new(0, "", "", allow, 0) unless data.is_a?(Hash)
      a = data["allow"]
      a.each { |x| allow << x.to_s } if a.is_a?(Array)
      MaintenanceState.new(data["retry"].to_i, data["secret"].to_s, data["message"].to_s, allow, data["since"].to_i)
    end

    #: (Integer, String, String, Array[String]) -> void
    def self.down!(retry_after, secret, message, allow)
      f = Maintenance.path
      dir = File.dirname(f)
      Dir.mkdir(dir) unless dir.empty? || File.directory?(dir)
      tmp = f + ".tmp"
      File.write(tmp, JSON.generate({ "retry" => retry_after, "secret" => secret, "message" => message,
                                      "allow" => allow, "since" => Time.now.to_i }))
      File.rename(tmp, f)
    end

    def self.up!
      f = Maintenance.path
      File.delete(f) if File.exist?(f)
    end

    #: (Array[String]) -> bool
    def self.command?(argv)
      a = argv[0].to_s
      a == "down" || a == "up"
    end

    # bin/<app> down [--retry N] [--secret S] [--message M] [--allow /prefix]... | up
    #: (Array[String]) -> void
    def self.command(argv)
      if argv[0].to_s == "up"
        Maintenance.up!
        puts "Application is now live."
        return
      end
      retry_after = 0
      secret = ""
      message = ""
      allow = [""]
      allow.pop
      i = 1
      while i < argv.size
        k = argv[i].to_s
        v = argv[i + 1].to_s
        case k
        when "--retry" then retry_after = v.to_i
        when "--secret" then secret = v
        when "--message" then message = v
        when "--allow" then allow << (v.start_with?("/") ? v : "/" + v)
        else
          i -= 1 # a flag without a value
        end
        i += 2
      end
      Maintenance.down!(retry_after, secret, message, allow)
      puts "Application is now in maintenance mode (#{Maintenance.path})."
      puts "Bypass: visit /#{secret} to set the bypass cookie." unless secret.empty?
    end

    #: (String) -> String
    def self.cookie_value(secret)
      Facet.hmac_sha256_hex(Facet.secret, "maintenance|" + secret)
    end

    #: (String) -> String
    def self.cookie_from(header)
      header.split(";").each do |pair|
        eq = pair.index("=")
        next unless eq
        return pair[(eq + 1)..].to_s.strip if pair[0, eq].to_s.strip == COOKIE
      end
      ""
    end

    # nil when the request may pass; else the 503 (or the bypass redirect).
    #: (Facet::Request, Facet::MaintenanceState) -> Facet::Response?
    def self.response(request, st)
      path = request.path
      hp = HEALTH[0].to_s
      return nil if !hp.empty? && path == hp
      st.allow.each { |a| return nil if path == a || path.start_with?(a.end_with?("/") ? a : a + "/") }
      sec = st.secret
      unless sec.empty?
        want = Maintenance.cookie_value(sec)
        got = Maintenance.cookie_from(request["cookie"].to_s)
        return nil if !got.empty? && Facet.secure_compare(got, want)
        if path.bytesize == sec.bytesize + 1 && Facet.secure_compare(path, "/" + sec)
          r = Response.new
          r.status = 302
          r.headers["Location"] = "/"
          # Secure like the session cookie (FACET_FORCE_SSL, session_options)
          # or when this request came over HTTPS: never sent in clear text.
          flags = $facet_session_secure || request.ssl? ? "; Secure" : ""
          r.headers["Set-Cookie"] = "#{COOKIE}=#{want}; Path=/; HttpOnly; SameSite=Lax; Max-Age=43200#{flags}"
          r.body = ""
          return r
        end
      end
      r = Response.new
      r.status = 503
      r.headers["Retry-After"] = st.retry_after.to_s if st.retry_after > 0
      r.headers["Cache-Control"] = "no-store"
      msg = st.message.empty? ? "We're down for maintenance and will be back shortly." : st.message
      if request.wants_json?
        r.content_type = CT_JSON
        r.body = JSON.generate({ "error" => msg, "status" => 503 })
        return r
      end
      page = ASSETS["/503.html"]
      if page
        r.content_type = "text/html; charset=utf-8"
        r.body = page.body
        return r
      end
      r.content_type = "text/html; charset=utf-8"
      r.body = "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>Down for maintenance</title>" \
               "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"></head>" \
               "<body style=\"font:16px/1.5 system-ui,sans-serif;max-width:40em;margin:15vh auto;padding:0 1em;color:#333\">" \
               "<h1>Down for maintenance</h1><p>#{Facet.escape_html(msg)}</p></body></html>\n"
      r
    end
  end
end
