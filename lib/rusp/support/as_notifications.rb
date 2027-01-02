# ActiveSupport::Notifications for an app's code and for gems:
#
#   ActiveSupport::Notifications.subscribe("sql.active_record") do |name, start, finish, id, payload|
#     Rails.logger.debug(payload[:sql])
#   end
#   ActiveSupport::Notifications.instrument("checkout.shop", order_id: 7) { charge }
#
# The framework's events (sql.active_record, process_action.action_controller,
# render_template.action_view, ...) reach a subscriber with Symbol keys in
# their payload. `rusp build` compiles this file in when the app's code names
# ActiveSupport::Notifications, or a gem requires active_support.
require_relative "request_log"

module ActiveSupport
  # instrument / subscribe between gems, and the framework's own events:
  # a subscriber also hears what Rusp publishes under Rails' names
  # (process_action.action_controller, sql.active_record,
  # render_template.action_view, ... -- lib/rusp/support/request_log.rb),
  # with the payload keyed by Symbols as Rails passes it. A block of one
  # parameter gets an Event (name, payload, duration, time, end); else
  # (name, started, finished, id, payload).
  module Notifications
    SUBSCRIBERS = [] #: Array[Array[untyped]]

    class Event
      attr_reader :name, :payload, :time, :end, :transaction_id

      def initialize(name, start, ending, transaction_id, payload)
        @name = name
        @time = start
        @end = ending
        @transaction_id = transaction_id
        @payload = payload
      end

      # Milliseconds.
      def duration
        (@end.to_f - @time.to_f) * 1000.0
      end

      def gc_time
        p = @payload[:gc_runtime]
        p.nil? ? 0.0 : p.to_f
      end

      def allocations
        0
      end
    end

    def self.instrument(name, payload = {})
      started = Time.now
      result = block_given? ? yield(payload) : nil
      finished = Time.now
      SUBSCRIBERS.each do |s|
        pat = s[0]
        hit = pat.nil? || (pat.is_a?(Regexp) ? pat.match?(name.to_s) : pat.to_s == name.to_s)
        Notifications.deliver(s[1], name.to_s, started, finished, payload) if hit
      end
      result
    end

    def self.deliver(cb, name, started, finished, payload)
      if cb.respond_to?(:arity) && cb.arity == 1
        cb.call(Event.new(name, started, finished, "", payload))
      else
        cb.call(name, started, finished, "", payload)
      end
    end

    def self.subscribe(pattern = nil, callback = nil, &block)
      s = [pattern, block || callback]
      SUBSCRIBERS << s
      $rusp_rl_as_events = true # (the framework publishes its events from now on)
      Rusp::RequestLog.refresh_flags
      s
    end

    def self.monotonic_subscribe(pattern = nil, callback = nil, &block)
      subscribe(pattern, callback, &block)
    end

    def self.unsubscribe(subscriber)
      SUBSCRIBERS.delete(subscriber)
      $rusp_rl_as_events = !SUBSCRIBERS.empty?
      Rusp::RequestLog.refresh_flags
      nil
    end

    #: (String) -> bool
    def self.rusp_listening?(name)
      SUBSCRIBERS.any? { |s| Notifications.rusp_matches?(s[0], name) }
    end

    def self.rusp_matches?(pat, name)
      pat.nil? || (pat.is_a?(Regexp) ? pat.match?(name) : pat.to_s == name)
    end

    # A framework event (d: microseconds) to the subscribers whose pattern
    # matches it.
    def self.rusp_publish(name, payload, d)
      finished = Time.now
      started = Time.at(finished.to_f - d / 1_000_000.0)
      sym = Notifications.symbol_payload(payload)
      SUBSCRIBERS.each do |s|
        Notifications.deliver(s[1], name, started, finished, sym) if Notifications.rusp_matches?(s[0], name)
      end
      nil
    end

    # The keys of the framework's event payloads, as the Symbols Rails
    # uses (a fixed table: no String#to_sym at run time).
    PAYLOAD_KEYS = { "controller" => :controller, "action" => :action, "params" => :params, "format" => :format,
                     "method" => :method, "path" => :path, "status" => :status, "view_runtime" => :view_runtime,
                     "db_runtime" => :db_runtime, "gc_runtime" => :gc_runtime, "queries_count" => :queries_count,
                     "cached_queries_count" => :cached_queries_count, "location" => :location, "sql" => :sql,
                     "name" => :name, "cached" => :cached, "binds" => :binds, "identifier" => :identifier,
                     "layout" => :layout, "count" => :count, "cache_hits" => :cache_hits, "job" => :job,
                     "job_id" => :job_id, "queue" => :queue, "exception" => :exception, "subject" => :subject,
                     "duration_ms" => :duration_ms }

    def self.symbol_payload(h)
      out = {}
      h.each do |k, v|
        sym = PAYLOAD_KEYS[k.to_s]
        out[sym] = v unless sym.nil?
      end
      out
    end
  end
end

module Rusp
  module RequestLog
    def self.notifications_listening?(name)
      ActiveSupport::Notifications.rusp_listening?(name)
    end

    def self.notifications_publish(name, payload, d)
      ActiveSupport::Notifications.rusp_publish(name, payload, d)
    end
  end
end
