# Facet::OAuth -- "Sign in with GitHub / Google / GitLab / ..." (Laravel
# Socialite, OmniAuth): the OAuth 2.0 authorization-code flow with PKCE
# (RFC 7636) and a state parameter, over Facet::HTTP. `facet generate
# oauth github google` writes the controller, routes and identities table
# around it.
#
#   # config/app.rb
#   Facet::OAuth.provider :github, client_id: ENV["GITHUB_CLIENT_ID"].to_s,
#                                  client_secret: ENV["GITHUB_CLIENT_SECRET"].to_s
#   Facet::OAuth.provider :google, client_id: ..., client_secret: ...
#   Facet::OAuth.provider :acme, client_id: ..., client_secret: ...,          # any OAuth 2 / OIDC provider
#                         authorize_url: "https://id.acme.test/oauth/authorize",
#                         token_url: "https://id.acme.test/oauth/token",
#                         userinfo_url: "https://id.acme.test/oauth/userinfo",
#                         scope: "openid email profile"
#
#   # a controller
#   def start                                 # GET /auth/:provider
#     redirect_to oauth_authorize_url(params[:provider], auth_url("/auth/#{params[:provider]}/callback")),
#                 allow_other_host: true
#   end
#
#   def callback                              # GET /auth/:provider/callback
#     profile = oauth_profile(params[:provider], auth_url(...))   # raises Facet::OAuth::Error
#     profile.uid / email / email_verified / name / avatar_url / access_token / raw
#   end
#
# The state and the PKCE verifier live in the (encrypted) session between
# the two requests; the callback refuses a missing or different state, a
# provider error, and a failed token exchange. The token and user requests
# block the worker like any Facet::HTTP call (a few hundred milliseconds).
module Facet
  module OAuth
    class Error < Facet::Error; end

    class Provider
      attr_reader :name, :client_id, :client_secret, :authorize_url, :token_url, :userinfo_url, :emails_url,
                  :scope, :uid_field, :email_field, :name_field, :avatar_field, :label

      def initialize(name, client_id, client_secret, authorize_url, token_url, userinfo_url, emails_url, scope,
                     uid_field, email_field, name_field, avatar_field, label)
        @name = name
        @client_id = client_id
        @client_secret = client_secret
        @authorize_url = authorize_url
        @token_url = token_url
        @userinfo_url = userinfo_url
        @emails_url = emails_url
        @scope = scope
        @uid_field = uid_field
        @email_field = email_field
        @name_field = name_field
        @avatar_field = avatar_field
        @label = label
      end
    end

    class Profile
      attr_reader :provider, :uid, :email, :name, :avatar_url, :access_token, :raw
      attr_accessor :email_verified

      def initialize(provider, uid, email, name, avatar_url, email_verified, access_token, raw)
        @provider = provider
        @uid = uid
        @email = email
        @name = name
        @avatar_url = avatar_url
        @email_verified = email_verified
        @access_token = access_token
        @raw = raw
      end
    end

    PROVIDERS = {}

    # Presets: authorize, token, userinfo, emails URL; scope; uid, email,
    # name, avatar fields; label.
    #: (String) -> Array[String]
    def self.preset(name)
      case name
      when "github"
        ["https://github.com/login/oauth/authorize", "https://github.com/login/oauth/access_token",
         "https://api.github.com/user", "https://api.github.com/user/emails", "read:user user:email",
         "id", "email", "name", "avatar_url", "GitHub"]
      when "google"
        ["https://accounts.google.com/o/oauth2/v2/auth", "https://oauth2.googleapis.com/token",
         "https://openidconnect.googleapis.com/v1/userinfo", "", "openid email profile",
         "sub", "email", "name", "picture", "Google"]
      when "gitlab"
        ["https://gitlab.com/oauth/authorize", "https://gitlab.com/oauth/token",
         "https://gitlab.com/oauth/userinfo", "", "openid email profile",
         "sub", "email", "name", "picture", "GitLab"]
      when "microsoft"
        ["https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
         "https://login.microsoftonline.com/common/oauth2/v2.0/token",
         "https://graph.microsoft.com/oidc/userinfo", "", "openid email profile",
         "sub", "email", "name", "picture", "Microsoft"]
      else
        ["", "", "", "", "openid email profile", "sub", "email", "name", "picture", name.capitalize]
      end
    end

    def self.provider(name, client_id:, client_secret:, authorize_url: nil, token_url: nil, userinfo_url: nil,
                      emails_url: nil, scope: nil, uid_field: nil, email_field: nil, name_field: nil,
                      avatar_field: nil, label: nil)
      n = name.to_s
      p = OAuth.preset(n)
      prov = Provider.new(n, client_id.to_s, client_secret.to_s,
                          authorize_url.nil? ? p[0] : authorize_url.to_s, token_url.nil? ? p[1] : token_url.to_s,
                          userinfo_url.nil? ? p[2] : userinfo_url.to_s, emails_url.nil? ? p[3] : emails_url.to_s,
                          scope.nil? ? p[4] : scope.to_s, uid_field.nil? ? p[5] : uid_field.to_s,
                          email_field.nil? ? p[6] : email_field.to_s, name_field.nil? ? p[7] : name_field.to_s,
                          avatar_field.nil? ? p[8] : avatar_field.to_s, label.nil? ? p[9] : label.to_s)
      if prov.authorize_url.empty? || prov.token_url.empty? || prov.userinfo_url.empty?
        raise Error, "OAuth provider #{n}: give authorize_url:, token_url: and userinfo_url: (no preset for #{n})"
      end
      PROVIDERS[n] = prov
    end

    #: (String) -> Facet::OAuth::Provider?
    def self.find(name)
      PROVIDERS[name]
    end

    #: (String) -> Facet::OAuth::Provider
    def self.fetch(name)
      p = PROVIDERS[name]
      raise NotFound, "no OAuth provider #{name}" if p.nil?
      p
    end

    def self.providers
      PROVIDERS.values
    end

    #: (String) -> String
    def self.escape(s)
      out = +""
      s.each_byte do |b|
        if (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 46 || b == 95 || b == 126
          out << b.chr
        else
          out << "%" << b.to_s(16).upcase.rjust(2, "0")
        end
      end
      out
    end

    # PKCE S256: BASE64URL(SHA256(verifier)), no padding.
    #: (String) -> String
    def self.challenge(verifier)
      Base64.urlsafe_encode64(Digest::SHA256.digest(verifier)).delete("=")
    end

    #: (Facet::OAuth::Provider, String, String, String) -> String
    def self.authorize_url(prov, redirect_uri, state, verifier)
      sep = prov.authorize_url.include?("?") ? "&" : "?"
      prov.authorize_url + sep + "response_type=code&client_id=" + OAuth.escape(prov.client_id) +
        "&redirect_uri=" + OAuth.escape(redirect_uri) + "&scope=" + OAuth.escape(prov.scope) +
        "&state=" + OAuth.escape(state) + "&code_challenge=" + OAuth.challenge(verifier) +
        "&code_challenge_method=S256"
    end

    # The code -> an access token (form-encoded POST, client credentials in
    # the body, as GitHub, Google and GitLab all accept).
    #: (Facet::OAuth::Provider, String, String, String) -> String
    def self.exchange(prov, code, redirect_uri, verifier)
      res = HTTP.post(prov.token_url, form: { "grant_type" => "authorization_code", "code" => code,
                                              "redirect_uri" => redirect_uri, "client_id" => prov.client_id,
                                              "client_secret" => prov.client_secret, "code_verifier" => verifier },
                                      headers: { "Accept" => "application/json", "User-Agent" => "Facet" })
      raise Error, "#{prov.name}: token request failed (HTTP #{res.status})" unless res.ok?
      data = res.json
      raise Error, "#{prov.name}: no access token in the response" unless data.is_a?(Hash)
      tok = data["access_token"]
      raise Error, "#{prov.name}: #{data["error"] || "no access token"}" if tok.nil? || tok.to_s.empty?
      tok.to_s
    end

    #: (Facet::OAuth::Provider, String) -> Facet::OAuth::Profile
    def self.fetch_profile(prov, token)
      hdrs = { "Authorization" => "Bearer " + token, "Accept" => "application/json", "User-Agent" => "Facet" }
      res = HTTP.get(prov.userinfo_url, headers: hdrs)
      raise Error, "#{prov.name}: user request failed (HTTP #{res.status})" unless res.ok?
      info = res.json
      raise Error, "#{prov.name}: the user response is not an object" unless info.is_a?(Hash)
      uid = info[prov.uid_field].to_s
      raise Error, "#{prov.name}: no #{prov.uid_field} in the user response" if uid.empty?
      email = info[prov.email_field].nil? ? "" : info[prov.email_field].to_s
      name = info[prov.name_field].nil? ? "" : info[prov.name_field].to_s
      name = info["login"].to_s if name.empty? && !info["login"].nil?
      avatar = info[prov.avatar_field].nil? ? "" : info[prov.avatar_field].to_s
      ev = info["email_verified"]
      verified = ev == true || ev.to_s == "true"
      # GitHub: the profile's email is public-only and carries no verified
      # flag; the emails endpoint lists them with primary/verified.
      unless prov.emails_url.empty?
        er = HTTP.get(prov.emails_url, headers: hdrs)
        if er.ok?
          list = er.json
          if list.is_a?(Array)
            list.each do |e|
              next unless e.is_a?(Hash) && e["primary"] == true
              email = e["email"].to_s
              verified = e["verified"] == true
            end
          end
        end
      end
      Profile.new(prov.name, uid, email.strip.downcase, name, avatar, verified, token, info)
    end
  end

  class Controller
    # The provider's authorization URL; remembers state and PKCE verifier
    # in the session. redirect_to it with allow_other_host: true.
    def oauth_authorize_url(provider, redirect_uri)
      prov = OAuth.fetch(provider.to_s)
      state = SecureRandom.urlsafe_base64(24)
      verifier = SecureRandom.urlsafe_base64(48)
      session[:_oauth_state] = state
      session[:_oauth_verifier] = verifier
      session[:_oauth_provider] = prov.name
      OAuth.authorize_url(prov, redirect_uri, state, verifier)
    end

    # Finishes the flow on the callback request: checks state, exchanges
    # the code (with the PKCE verifier), fetches the user. Raises
    # Facet::OAuth::Error on any failure.
    def oauth_profile(provider, redirect_uri)
      prov = OAuth.fetch(provider.to_s)
      want = session[:_oauth_state].to_s
      verifier = session[:_oauth_verifier].to_s
      started = session[:_oauth_provider].to_s
      session.delete(:_oauth_state)
      session.delete(:_oauth_verifier)
      session.delete(:_oauth_provider)
      err = params[:error].to_s
      raise OAuth::Error, "#{prov.label}: #{params[:error_description].to_s.empty? ? err : params[:error_description].to_s}" unless err.empty?
      got = params[:state].to_s
      if want.empty? || got.empty? || started != prov.name || !Facet.secure_compare(got, want)
        raise OAuth::Error, "#{prov.label}: the sign-in request expired or was not started here; please try again"
      end
      code = params[:code].to_s
      raise OAuth::Error, "#{prov.label}: no authorization code" if code.empty?
      OAuth.fetch_profile(prov, OAuth.exchange(prov, code, redirect_uri, verifier))
    end
  end
end
