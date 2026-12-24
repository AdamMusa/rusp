# Feature flags (Laravel Pennant, the Flipper gem, FunWithFlags):
#
#   # config/app.rb
#   Facet.feature(:new_checkout) { |user| !user.nil? && user.beta? }   # a resolver
#   Facet.feature(:dark_mode)                                          # off unless switched on
#   Facet.feature(:search_v2, default: true)
#
#   Facet::Feature.active?(:new_checkout, current_user)
#   feature_active?(:new_checkout)              # controllers and views: for current_user
#   feature_active_for?(:new_checkout, team)    # for another actor
#   Facet::Feature.activate(:dark_mode)         # on for everyone
#   Facet::Feature.activate(:dark_mode, user)   # on for one actor (any record, or a String)
#   Facet::Feature.deactivate(:dark_mode, user) # off for one actor (wins over everything else)
#   Facet::Feature.activate_percentage(:new_checkout, 25)  # 25% of actors, stable per actor
#   Facet::Feature.forget(:dark_mode, user) / purge(:dark_mode)
#   Facet::Feature.list                         # every flag with its global state
#
#   bin/shop features                           # the same list
#   bin/shop features:enable dark_mode [User:5] / features:disable / features:percentage new_checkout 25
#
# How a flag is decided for an actor, first match wins: a row for that
# actor; the global on/off row; the percentage (a hash of flag + actor,
# so the same actor stays in or out as the percentage grows); the
# resolver block; the default. Overrides live in `facet_features` (a
# framework migration), so they hold across workers and restarts; each
# check is one indexed query, memoized for the rest of the request.
module Facet
  class CreateFacetFeatures < Migration
    def change
      create_table :facet_features do |t|
        t.string :feature, null: false
        t.string :scope, null: false
        t.integer :value, null: false, default: 0
        t.timestamps
      end
      add_index :facet_features, [:feature, :scope], unique: true
    end
  end
  MIGRATIONS << CreateFacetFeatures.new(140, "create facet_features")

  class FeatureDefinition
    attr_reader :name #: String
    attr_reader :default #: bool
    attr_reader :resolver

    def initialize(name, default, resolver)
      @name = name
      @default = default
      @resolver = resolver
    end
  end

  FEATURES = {}

  def self.feature(name, default: false, &block)
    FEATURES[name.to_s] = FeatureDefinition.new(name.to_s, default ? true : false, block)
  end

  module Feature
    GLOBAL = "*"
    PERCENT = "%"

    # "User:5" for a record, the String itself, "" for nobody.
    def self.scope_of(actor)
      return "" if actor.nil?
      return actor if actor.is_a?(String)
      actor.class.name.to_s + ":" + actor.id.to_s
    end

    #: (String) -> Facet::FeatureDefinition
    def self.definition(name)
      d = FEATURES[name]
      raise Error, "unknown feature #{name} (declare it with Facet.feature :#{name})" if d.nil?
      d
    end

    def self.active?(name, actor = nil)
      n = name.to_s
      d = Feature.definition(n)
      sc = Feature.scope_of(actor)
      rows = DB.execute("SELECT scope, value FROM facet_features WHERE feature = ? AND scope IN (?, ?, ?)",
                        [n, sc, GLOBAL, PERCENT])
      own = -1
      global = -1
      pct = -1
      rows.each do |r|
        s = r["scope"].to_s
        v = r["value"].to_i
        if s == GLOBAL
          global = v
        elsif s == PERCENT
          pct = v
        elsif !sc.empty? && s == sc
          own = v
        end
      end
      return own == 1 if own >= 0
      return global == 1 if global >= 0
      return true if pct > 0 && !sc.empty? && Feature.bucket(n, sc) < pct
      res = d.resolver
      return (res.call(actor) ? true : false) unless res.nil?
      d.default
    end

    def self.inactive?(name, actor = nil)
      !Feature.active?(name, actor)
    end

    # 0..99, stable for a flag and an actor.
    #: (String, String) -> Integer
    def self.bucket(name, scope)
      Digest::SHA256.hexdigest(name + "|" + scope)[0, 8].to_i(16) % 100
    end

    def self.activate(name, actor = nil)
      Feature.store(name.to_s, actor.nil? ? GLOBAL : Feature.scope_of(actor), 1)
    end

    def self.deactivate(name, actor = nil)
      Feature.store(name.to_s, actor.nil? ? GLOBAL : Feature.scope_of(actor), 0)
    end

    def self.activate_percentage(name, percent)
      Feature.store(name.to_s, PERCENT, percent.to_i.clamp(0, 100))
    end

    # Drops an actor's override (or the global one with no actor).
    def self.forget(name, actor = nil)
      DB.execute("DELETE FROM facet_features WHERE feature = ? AND scope = ?",
                 [name.to_s, actor.nil? ? GLOBAL : Feature.scope_of(actor)])
      nil
    end

    # Every override of a flag.
    def self.purge(name)
      DB.execute("DELETE FROM facet_features WHERE feature = ?", [name.to_s])
      nil
    end

    #: (String, String, Integer) -> bool
    def self.store(name, scope, value)
      Feature.definition(name)
      now = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
      DB.execute("DELETE FROM facet_features WHERE feature = ? AND scope = ?", [name, scope])
      DB.execute("INSERT INTO facet_features (feature, scope, value, created_at, updated_at) VALUES (?, ?, ?, ?, ?)",
                 [name, scope, value, now, now])
      true
    end

    # [{"name", "global" ("on"/"off"/""), "percentage", "actors" (overrides), "default", "resolver"}]
    def self.list
      out = []
      FEATURES.keys.sort.each do |n|
        d = FEATURES[n]
        global = ""
        pct = 0
        actors = 0
        DB.execute("SELECT scope, value FROM facet_features WHERE feature = ?", [n]).each do |r|
          s = r["scope"].to_s
          if s == GLOBAL
            global = r["value"].to_i == 1 ? "on" : "off"
          elsif s == PERCENT
            pct = r["value"].to_i
          else
            actors += 1
          end
        end
        out << { "name" => n, "global" => global, "percentage" => pct, "actors" => actors,
                 "default" => d.default, "resolver" => !d.resolver.nil? }
      end
      out
    end

    # Before Facet.run in the generated main: answers `bin/<app> features...`
    # (after opening and migrating the database) and exits.
    def self.dispatch(argv)
      return unless Feature.command?(argv)
      Facet.boot_database(true)
      Feature.command(argv)
      exit(0)
    end

    #: (Array[String]) -> bool
    def self.command?(argv)
      a = argv[0].to_s
      a == "features" || a.start_with?("features:")
    end

    # bin/<app> features | features:enable NAME [SCOPE] | features:disable NAME [SCOPE]
    #                    | features:percentage NAME N | features:forget NAME [SCOPE]
    def self.command(argv)
      cmd = argv[0].to_s
      name = argv[1].to_s
      scope = argv[2]
      actor = scope.nil? || scope.empty? ? nil : scope.to_s
      case cmd
      when "features:enable" then Feature.activate(name, actor)
      when "features:disable" then Feature.deactivate(name, actor)
      when "features:percentage" then Feature.activate_percentage(name, argv[2].to_i)
      when "features:forget" then Feature.forget(name, actor)
      end
      Feature.list.each do |f|
        state = f["global"].to_s.empty? ? (f["default"] ? "default on" : "default off") : f["global"].to_s
        extra = +""
        extra << ", #{f["percentage"]}% of actors" if f["percentage"].to_i > 0
        extra << ", #{f["actors"]} actor override(s)" if f["actors"].to_i > 0
        extra << ", resolver" if f["resolver"] == true
        puts "#{f["name"].to_s.ljust(24)} #{state}#{extra}"
      end
    end
  end

  class Controller
    # Who flags are decided for: current_user (override to change it).
    def feature_actor
      current_user
    end

    def current_user
      nil
    end

    # feature_active?(:new_checkout) in actions and views, for feature_actor;
    # memoized for the rest of the request.
    def feature_active?(name)
      feature_active_for?(name, feature_actor)
    end

    def feature_active_for?(name, actor)
      key = name.to_s + "|" + Feature.scope_of(actor)
      memo = @facet_feature_memo
      if memo.nil?
        memo = {}
        @facet_feature_memo = memo
      end
      v = memo[key]
      return v == true unless v.nil?
      r = Feature.active?(name, actor)
      memo[key] = r
      r
    end

    def feature_inactive?(name)
      !feature_active?(name)
    end
  end
end
