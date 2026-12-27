# Health probes for the health check route (GET /up), loaded by `rusp
# build` when config/app.rb (or app code) uses them:
#
#   Rusp.health_check "/up", database: true          # SELECT 1 on each check
#   Rusp.health_probe(:cache) { Rusp.cache.write("health", 1); true }
#   Rusp.health_probe(:disk) { File.writable?("storage") }
#
# Every probe runs on each check. All passing: 200 with the configured body
# ("OK"); any failing (false, or an exception): 503 "FAILED". Clients that
# ask for JSON get the details either way:
#
#   {"status":"ok","checks":{"database":{"status":"ok","ms":0},"cache":{...}}}
#
# Failing probes are logged with their exception; the response names only
# the probe, never the error text.
module Rusp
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

  # The database probe (rusp/support/health_db defines it for apps with
  # a database).
  #: () -> bool
  def self.health_database_ok?
    raise Error, "Rusp.health_check database: true needs a database (app/models or db/migrate)"
  end

  class HealthController < Controller
    def show
      # Stopping (RUSP_DRAIN_DELAY_MS): out of rotation, still serving.
      if $rusp_draining
        if request.wants_json?
          render json: { "status" => "draining" }, status: 503
        else
          render plain: "DRAINING", status: 503
        end
        return
      end
      results = {}
      ok = true
      if HEALTH[2].to_s == "1"
        ok = rusp_probe("database", nil, results) && ok
      end
      HEALTH_PROBES.each { |p| ok = rusp_probe(p.name, p.block, results) && ok }
      # A failed supervision group (lib/rusp/server/supervision.rb) fails the check too.
      bad = Supervision.health_failure
      unless bad.empty?
        results["supervision"] = { "status" => "failed", "ms" => 0 }
        ok = false
      end
      if request.wants_json?
        body = { "status" => ok ? "ok" : "failed", "checks" => results }
        body["supervision"] = bad unless bad.empty?
        render json: body, status: ok ? 200 : 503
      else
        render plain: ok ? HEALTH[1].to_s : bad.empty? ? "FAILED" : "FAILED: #{bad}", status: ok ? 200 : 503
      end
    end

    private

    def rusp_probe(name, block, results)
      t0 = Native.rusp_now_ms
      good = false
      begin
        good = block.nil? ? Rusp.health_database_ok? : (block.call ? true : false)
      rescue StandardError => e
        Rusp.log_error(e, "health probe #{name}")
        good = false
      end
      results[name] = { "status" => good ? "ok" : "failed", "ms" => Native.rusp_now_ms - t0 }
      good
    end
  end
end
