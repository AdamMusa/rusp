# API mode: what a decoupled frontend (React, Vue, Svelte, mobile apps...)
# needs from the backend, Laravel-style.
#
#   # config/app.rb
#   Facet.cors origins: ["http://localhost:5173"], credentials: true
#
#   Facet.routes do
#     namespace :api do
#       resources :posts
#     end
#     cable "/cable"
#     spa_fallback            # unknown GET paths serve public/index.html
#   end
#
#   class Api::PostsController < Facet::Controller
#     rate_limit to: 60, within: 60   # per client IP, across all workers
#   end
#
# Token authentication (Sanctum-style personal access tokens) is in
# facet/tokens.
require_relative "../security/rate_limit" # the shared counters (set-associative, fails closed)

module Facet
  class CorsConfig
    attr_reader :origins, :methods, :headers, :credentials, :max_age, :expose

    def initialize(origins, methods, headers, credentials, max_age, expose)
      @origins = origins
      @methods = methods
      @headers = headers
      @credentials = credentials
      @max_age = max_age
      @expose = expose
    end

    #: (String) -> bool
    def allows?(origin)
      @origins.include?("*") || @origins.include?(origin)
    end
  end

  class RateLimit
    attr_reader :owner, :limit, :window, :only, :except

    def initialize(owner, limit, window, only, except)
      @owner = owner
      @limit = limit
      @window = window
      @only = only
      @except = except
    end

    def applies_to?(action)
      return false if !@only.empty? && !@only.include?(action)
      return false if @except.include?(action)
      true
    end
  end

  RATE_LIMITS = []
  $facet_rl_base = 0

  def self.cors(origins: "*", methods: %w[GET POST PUT PATCH DELETE OPTIONS],
                headers: %w[Content-Type Authorization X-CSRF-Token X-Requested-With Accept],
                credentials: false, max_age: 600, expose: [])
    list = origins.is_a?(Array) ? origins.map(&:to_s) : [origins.to_s]
    # "*" with credentials would reflect every Origin with
    # Allow-Credentials: any site could read logged-in responses (and the
    # CSRF token in them). rack-cors refuses the same combination.
    if credentials && list.include?("*")
      raise ArgumentError, "Facet.cors: credentials: true needs an explicit list of origins, not \"*\""
    end
    APP.cors = CorsConfig.new(list, methods.join(", "), headers.join(", "), credentials, max_age.to_i, expose.join(", "))
  end

  # Error bodies as JSON ({"error": ..., "status": ...}) for every request,
  # not only those that ask for JSON.
  def self.api_only!
    APP.json_errors = true
  end

  # Counts one hit for `key` in the shared rate-limit table (all workers);
  # true once more than `limit` hits fell in the current `within`-second
  # window. For limits that are not per IP and route -- per account:
  #   return lockout if Facet.throttled?("two_factor:#{user.id}", 10, 900)
  def self.throttled?(key, limit, within)
    $facet_rl_base = RateLimitTable.facet_rls_create if $facet_rl_base == 0
    w = within.to_i > 0 ? within.to_i : 60
    k = "throttle|" + key.to_s
    n = $facet_rl_store.empty? ? -1 : Facet.rate_limit_hit(k, w, Time.now.to_i / w)
    n = RateLimitTable.facet_rls_hit($facet_rl_base, k.hash, Time.now.to_i / w) if n < 0
    n > limit.to_i
  end

  # A rate-limit counter other than the shared-memory table (one server):
  # an integration's (Redis: every server) subclasses this and registers an
  # instance by name; config/app.rb picks it with Facet.rate_limit_store.
  class RateLimitStore
    # Counts one hit for key in window `win` (of `window` seconds); answers
    # the hits so far, or -1 to count in the shared-memory table instead
    # (the store is unavailable).
    #: (String, Integer, Integer) -> Integer
    def hit(key, window, win)
      -1
    end
  end

  RATE_LIMIT_STORES = {} # name -> Facet::RateLimitStore
  $facet_rl_store = "" # "" = the shared-memory table

  #: (String, Facet::RateLimitStore) -> void
  def self.register_rate_limit_store(name, store)
    RATE_LIMIT_STORES[name.to_s] = store
    nil
  end

  # config/app.rb: Facet.rate_limit_store :redis (or :memory, the default).
  def self.rate_limit_store(name)
    n = name.to_s
    if n == "memory" || n.empty?
      $facet_rl_store = ""
      return nil
    end
    raise ArgumentError, "rate_limit_store: :#{n} is not compiled in (memory, #{RATE_LIMIT_STORES.keys.join(", ")})" unless RATE_LIMIT_STORES.key?(n)
    $facet_rl_store = n
    nil
  end

  #: (String, Integer, Integer) -> Integer
  def self.rate_limit_hit(key, window, win)
    st = RATE_LIMIT_STORES[$facet_rl_store]
    st.nil? ? -1 : st.hit(key, window, win)
  end

  class Controller
    # Laravel's throttle: at most `to` requests per `within` seconds per
    # client IP (and route), counted in shared memory by all workers.
    # Over the limit: 429 with Retry-After.
    def self.rate_limit(to:, within: 60, only: nil, except: nil)
      $facet_rl_base = RateLimitTable.facet_rls_create if $facet_rl_base == 0
      RATE_LIMITS << RateLimit.new(name.to_s, to.to_i, within.to_i, Controller.names(only), Controller.names(except))
    end

    def facet_rate_limited?(route)
      rules = route.rate_limits
      return false if rules.empty?
      now = Time.now.to_i
      ip = request.remote_ip
      rules.each do |rl|
        win = now / rl.window
        skey = ip + "|" + route.verb + " " + route.pattern + "|" + rl.limit.to_s
        n = $facet_rl_store.empty? ? -1 : Facet.rate_limit_hit(skey, rl.window, win) # Facet.rate_limit_store
        n = RateLimitTable.facet_rls_hit($facet_rl_base, skey.hash, win) if n < 0
        next if n <= rl.limit
        retry_after = rl.window - (now % rl.window)
        @response.headers["Retry-After"] = retry_after.to_s
        @response.headers["X-RateLimit-Limit"] = rl.limit.to_s
        render json: { error: "Too Many Requests", retry_after: retry_after }, status: :too_many_requests
        return true
      end
      false
    end
  end
end

# Rails' names for the controller base class, so
# `class ApplicationController < ActionController::Base` reads as written
# (`facet build` already treats both as controller roots).
module ActionController
  Base = Facet::Controller
  API = Facet::Controller
end
