# Content-Security-Policy and Permissions-Policy as Rails writes them:
#
#   Facet.content_security_policy do |p|
#     p.default_src :self, :https
#     p.img_src     :self, :https, :data
#     p.object_src  :none
#     p.script_src  :self, :nonce        # nonce: see content_security_policy_nonce
#     p.style_src   :self, :unsafe_inline
#     p.report_uri  "/csp-reports"
#   end
#   Facet.content_security_policy(report_only: true) { |p| ... }
#   Facet.permissions_policy { |p| p.camera :none; p.geolocation :self }
#
# The policy is compiled to one header line at boot and sent with the
# other security headers (one precomputed string: no per-request work).
# A policy whose script-src or style-src names :nonce is sent without the
# nonce source until a view calls `content_security_policy_nonce`; that
# response then carries the policy with its own random nonce.
module Facet
  class CSPBuilder
    # @rbs @parts: Array[String]
    # @rbs @nonce_parts: Array[String]

    def initialize
      @parts = [""]
      @parts.clear
      @nonce_parts = [""]
      @nonce_parts.clear
    end

    #: (untyped) -> String
    def self.source(s)
      return s.to_s unless s.is_a?(Symbol)
      case s
      when :self then "'self'"
      when :none then "'none'"
      when :unsafe_inline then "'unsafe-inline'"
      when :unsafe_eval then "'unsafe-eval'"
      when :unsafe_hashes then "'unsafe-hashes'"
      when :strict_dynamic then "'strict-dynamic'"
      when :report_sample then "'report-sample'"
      when :wasm_unsafe_eval then "'wasm-unsafe-eval'"
      when :data then "data:"
      when :blob then "blob:"
      when :https then "https:"
      when :http then "http:"
      when :wss then "wss:"
      when :ws then "ws:"
      when :mediastream then "mediastream:"
      when :filesystem then "filesystem:"
      else "'" + s.to_s.tr("_", "-") + "'"
      end
    end

    #: (String, Array[untyped]) -> void
    def directive(name, sources)
      plain = name
      nonced = name
      sources.each do |s|
        if s == :nonce
          nonced += " '{{nonce}}'"
        else
          src = CSPBuilder.source(s)
          # (a value with ; or a line break would add directives or header lines)
          raise ArgumentError, "CSP source #{src.inspect} contains ; or a line break" if src.match?(/[;\r\n,]/)
          plain += " " + src
          nonced += " " + src
        end
      end
      @parts << plain
      @nonce_parts << nonced
    end

    def default_src(*s);     directive("default-src", s); end
    def script_src(*s);      directive("script-src", s); end
    def script_src_elem(*s); directive("script-src-elem", s); end
    def style_src(*s);       directive("style-src", s); end
    def style_src_elem(*s);  directive("style-src-elem", s); end
    def img_src(*s);         directive("img-src", s); end
    def font_src(*s);        directive("font-src", s); end
    def connect_src(*s);     directive("connect-src", s); end
    def media_src(*s);       directive("media-src", s); end
    def object_src(*s);      directive("object-src", s); end
    def frame_src(*s);       directive("frame-src", s); end
    def child_src(*s);       directive("child-src", s); end
    def worker_src(*s);      directive("worker-src", s); end
    def manifest_src(*s);    directive("manifest-src", s); end
    def frame_ancestors(*s); directive("frame-ancestors", s); end
    def base_uri(*s);        directive("base-uri", s); end
    def form_action(*s);     directive("form-action", s); end
    def report_uri(uri);     directive("report-uri", [uri.to_s]); end
    def report_to(group);    directive("report-to", [group.to_s]); end
    def upgrade_insecure_requests(on = true); directive("upgrade-insecure-requests", []) if on; end
    def sandbox(*s);         directive("sandbox", s); end

    #: () -> String
    def policy
      @parts.join("; ")
    end

    # The policy with a "{{nonce}}" placeholder, or "" when none is named.
    #: () -> String
    def nonce_policy
      p = @nonce_parts.join("; ")
      p.include?("{{nonce}}") ? p : ""
    end
  end

  # Permissions-Policy: feature=(allowlist), Rails' DSL.
  class PermissionsBuilder
    # @rbs @parts: Array[String]

    def initialize
      @parts = [""]
      @parts.clear
    end

    #: (String, Array[untyped]) -> void
    def feature(name, origins)
      list = origins.map do |o|
        if o == :none
          ""
        elsif o == :self
          "self"
        elsif o == :all || o == "*"
          "*"
        else
          s = o.to_s
          raise ArgumentError, "Permissions-Policy origin #{s.inspect} is not an origin" unless s.match?(/\Ahttps?:\/\/[A-Za-z0-9.\-:\[\]]+\z/)
          "\"" + s + "\""
        end
      end
      @parts << name + "=(" + list.reject(&:empty?).join(" ") + ")"
    end

    def accelerometer(*o);   feature("accelerometer", o); end
    def autoplay(*o);        feature("autoplay", o); end
    def camera(*o);          feature("camera", o); end
    def display_capture(*o); feature("display-capture", o); end
    def fullscreen(*o);      feature("fullscreen", o); end
    def geolocation(*o);     feature("geolocation", o); end
    def gyroscope(*o);       feature("gyroscope", o); end
    def magnetometer(*o);    feature("magnetometer", o); end
    def microphone(*o);      feature("microphone", o); end
    def midi(*o);            feature("midi", o); end
    def payment(*o);         feature("payment", o); end
    def picture_in_picture(*o); feature("picture-in-picture", o); end
    def publickey_credentials_get(*o); feature("publickey-credentials-get", o); end
    def screen_wake_lock(*o); feature("screen-wake-lock", o); end
    def usb(*o);             feature("usb", o); end
    def web_share(*o);       feature("web-share", o); end

    #: () -> String
    def policy
      @parts.join(", ")
    end
  end

  # The CSP template of the policy that names :nonce ("" when none does)
  # and its header name.
  $facet_csp_nonce_policy = ""
  $facet_csp_header = "Content-Security-Policy"

  # Facet.content_security_policy "default-src 'self'"          (a string), or
  # Facet.content_security_policy { |p| p.default_src :self }   (the DSL).
  # nil (or false) removes the header.
  def self.content_security_policy(policy = "", report_only: false)
    name = report_only ? "Content-Security-Policy-Report-Only" : "Content-Security-Policy"
    other = report_only ? "Content-Security-Policy" : "Content-Security-Policy-Report-Only"
    text = policy.to_s
    $facet_csp_nonce_policy = ""
    if block_given?
      b = CSPBuilder.new
      yield b
      text = b.policy
      $facet_csp_nonce_policy = b.nonce_policy
    end
    $facet_csp_header = name
    Facet.security_headers({ other => nil, name => (policy.nil? || policy == false ? nil : text) })
  end

  # Facet.permissions_policy { |p| p.camera :none; p.geolocation :self }
  def self.permissions_policy(policy = "")
    text = policy.to_s
    if block_given?
      b = PermissionsBuilder.new
      yield b
      text = b.policy
    end
    Facet.security_headers({ "Permissions-Policy" => (policy.nil? || policy == false ? nil : text) })
  end
end
