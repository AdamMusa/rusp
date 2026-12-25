# The cable adapter registry: how broadcasts reach other servers (Action
# Cable's adapters). Within one server the shared-memory hub (cable.rb)
# delivers every broadcast to every worker; an adapter also carries them to
# the other servers. The database adapter (Solid Cable style,
# rusp/cable/database_adapter) is core; others are integrations (Redis)
# that subclass Rusp::CableAdapter and register an instance by name:
#
#   Rusp.register_cable_adapter("redis", RedisCableAdapter.new)
#
#   # config/app.rb
#   Rusp.cable_adapter :redis, channel_prefix: "shop"
#
# The hub calls Rusp.cable_db_publish for each broadcast and the first event
# loop of each worker calls Rusp.cable_db_poll on its tick (the hooks in
# cable.rb and server.rb, set off by $rusp_cable_db); this file routes both
# to the adapter chosen. Only apps that call Rusp.cable_adapter compile it.
module Rusp
  class CableAdapter
    # The options given to Rusp.cable_adapter, as strings.
    #: (Hash[String, String]) -> void
    def configure(options)
      nil
    end

    # A broadcast made in this server: send it to the others.
    #: (String, String) -> void
    def publish(stream, payload)
      nil
    end

    # From the first event loop's tick (milliseconds): deliver what other
    # servers broadcast with loop_.cable_deliver(stream, payload). Must not
    # block the loop.
    def poll(loop_, now)
      nil
    end
  end

  CABLE_ADAPTERS = {} # name -> Rusp::CableAdapter
  $rusp_cable_adapter = ""

  #: (String, Rusp::CableAdapter) -> void
  def self.register_cable_adapter(name, adapter)
    CABLE_ADAPTERS[name.to_s] = adapter
    nil
  end

  # Rusp.cable_adapter :database, polling_interval: 0.1, message_retention: 86_400
  # Rusp.cable_adapter :redis, channel_prefix: "shop"
  def self.cable_adapter(name, **options)
    n = name.to_s
    a = CABLE_ADAPTERS[n]
    raise ArgumentError, "cable_adapter: :#{n} is not compiled in (#{CABLE_ADAPTERS.keys.join(", ")})" if a.nil?
    opts = {}
    options.each { |k, v| opts[k.to_s] = v.to_s }
    a.configure(opts)
    $rusp_cable_adapter = n
    $rusp_cable_db = true
    nil
  end

  #: (String, String) -> void
  def self.cable_db_publish(stream, payload)
    a = CABLE_ADAPTERS[$rusp_cable_adapter]
    a.publish(stream, payload) unless a.nil?
    nil
  end

  def self.cable_db_poll(loop_, now)
    a = CABLE_ADAPTERS[$rusp_cable_adapter]
    a.poll(loop_, now) unless a.nil?
    nil
  end
end
