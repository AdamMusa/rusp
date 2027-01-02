module Rusp
  # A condition on the request a route needs besides its path
  # (request-based constraints).
  #
  #   constraints(subdomain: "api") do ... end
  #   get "/", to: "admin#home", constraints: { host: /\Aadmin\./ }
  #   get "/beta", to: "beta#show", constraints: ->(req) { req.cookies_header.include?("beta=1") }
  #   constraints(AdminOnly.new) do ... end     # class AdminOnly < Rusp::RouteConstraint
  #   api_version 2, header: "X-API-Version" do resources :posts end
  #
  # A route whose constraint fails falls through to the next route of the
  # same verb and path (declared later).
  class RouteConstraint
    #: (Rusp::Request) -> bool
    def matches?(request)
      true
    end

    #: () -> String
    def describe
      "request"
    end

    # (So a constraint answers `call` as a lambda does: Spinel may type the
    # value a LambdaConstraint holds as any constraint.)
    #: (Rusp::Request) -> bool
    def call(request)
      matches?(request)
    end
  end

  # subdomain: / host: / domain: with a String (equal) or a Regexp (matches).
  class HostConstraint < RouteConstraint
    # @rbs @kind: String
    # @rbs @text: String
    # @rbs @re: Regexp?
    # @rbs @desc: String

    #: (String, String, Regexp?) -> void
    def initialize(kind, text, re)
      @kind = kind
      @text = text
      @re = re
      # (described here, where the Regexp is still typed: an inspect of the
      # ivar would have every class's inspect as a candidate)
      @desc = "#{kind}: #{re ? re.inspect : text.inspect}"
    end

    #: (Rusp::Request) -> bool
    def matches?(request)
      v = case @kind
          when "subdomain" then request.subdomain
          when "domain" then request.domain
          else request.host_name
          end
      re = @re
      return !v.match(re).nil? if re
      v == @text
    end

    #: () -> String
    def describe
      @desc
    end
  end

  # constraints: ->(request) { ... }
  class LambdaConstraint < RouteConstraint
    def initialize(fn)
      @fn = fn
    end

    #: (Rusp::Request) -> bool
    def matches?(request)
      # (a local with an is_a? test: Spinel types the constraint list
      # loosely, and an app with no lambda constraint has no Proc here)
      f = @fn
      return (f.call(request) ? true : false) if f.is_a?(Proc)
      false
    end

    #: () -> String
    def describe
      "lambda"
    end
  end

  # api_version 2 (header:, accept:, param:, default:): the version a
  # request asks for, from (in order) a header (X-API-Version unless
  # header: names another), the Accept header
  # (application/vnd.APP.v2+json or application/json; version=2), or a
  # query parameter (api_version=2); a request that names none gets the
  # default version.
  class ApiVersionConstraint < RouteConstraint
    #: (String, bool, String, String) -> void
    def initialize(version, default, header, param)
      @version = version
      @default = default
      @header = header.downcase
      @param = param
    end

    #: (Rusp::Request) -> bool
    def matches?(request)
      asked = ApiVersionConstraint.requested(request, @header, @param)
      asked.empty? ? @default : asked == @version
    end

    #: (Rusp::Request, String, String) -> String
    def self.requested(request, header, param)
      h = request[header]
      return h.strip.delete_prefix("v") if h && !h.strip.empty?
      acc = request["accept"].to_s
      unless acc.empty?
        m = acc.match(/vnd\.[\w.-]*?\.?v(\d+(?:\.\d+)?)(?:\+\w+)?/i) || acc.match(/;\s*version=["']?v?(\d+(?:\.\d+)?)/i)
        return m[1].to_s if m
      end
      unless param.empty?
        qm = request.query_string.match(Rusp.regexp('(?:\A|&)' + param + '=v?(\d+(?:\.\d+)?)'))
        return qm[1].to_s if qm
      end
      ""
    end

    #: () -> String
    def describe
      "api_version: #{@version}#{@default ? " (default)" : ""}"
    end
  end

  class Request
    # "api" for api.example.com; "a.b" for a.b.example.com; "" for
    # example.com, localhost or an IP address (request.subdomain,
    # tld_length 1; RUSP_TLD_LENGTH for example.co.uk).
    #: () -> String
    def subdomain
      labels = Request.host_labels(host_name)
      n = labels.size - 1 - Request.tld_length
      n <= 0 ? "" : labels[0, n].to_a.join(".")
    end

    #: () -> String
    def domain
      labels = Request.host_labels(host_name)
      n = Request.tld_length + 1
      return labels.join(".") if labels.size <= n
      labels[labels.size - n, n].to_a.join(".")
    end

    #: (String) -> Array[String]
    def self.host_labels(h)
      return [h] if h.empty? || h.match?(/\A[\d.]+\z/) || h.include?(":")
      h.split(".")
    end

    #: () -> Integer
    def self.tld_length
      t = ENV["RUSP_TLD_LENGTH"].to_s
      t.empty? ? 1 : t.to_i
    end
  end
end
