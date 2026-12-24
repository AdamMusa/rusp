# Health probes for the health check route (GET /up), loaded by `facet
# build` when config/app.rb (or app code) uses them:
#
#   Facet.health_check "/up", database: true          # SELECT 1 on each check
#   Facet.health_probe(:cache) { Facet.cache.write("health", 1); true }
#   Facet.health_probe(:disk) { File.writable?("storage") }
#
# Every probe runs on each check. All passing: 200 with the configured body
# ("OK"); any failing (false, or an exception): 503 "FAILED". Clients that
# ask for JSON get the details either way:
#
#   {"status":"ok","checks":{"database":{"status":"ok","ms":0},"cache":{...}}}
#
# Failing probes are logged with their exception; the response names only
# the probe, never the error text.
module Facet
  class HealthProbe
    attr_reader :name #: String
    attr_reader :block

    def initialize(name, block)
      @name = name
      @block = block
    end
  end

  HEALTH_PROBES = []

  def self.health_probe(name, &block)
    HEALTH_PROBES << HealthProbe.new(name.to_s, block)
  end

  # The database probe (facet/support/health_db defines it for apps with
  # a database).
  #: () -> bool
  def self.health_database_ok?
    raise Error, "Facet.health_check database: true needs a database (app/models or db/migrate)"
  end

  class HealthController < Controller
    def show
      results = {}
      ok = true
      if HEALTH[2].to_s == "1"
        ok = facet_probe("database", nil, results) && ok
      end
      HEALTH_PROBES.each { |p| ok = facet_probe(p.name, p.block, results) && ok }
      if request.wants_json?
        render json: { "status" => ok ? "ok" : "failed", "checks" => results }, status: ok ? 200 : 503
      else
        render plain: ok ? HEALTH[1].to_s : "FAILED", status: ok ? 200 : 503
      end
    end

    private

    def facet_probe(name, block, results)
      t0 = Native.facet_now_ms
      good = false
      begin
        good = block.nil? ? Facet.health_database_ok? : (block.call ? true : false)
      rescue StandardError => e
        Facet.log_error(e, "health probe #{name}")
        good = false
      end
      results[name] = { "status" => good ? "ok" : "failed", "ms" => Native.facet_now_ms - t0 }
      good
    end
  end
end
