# The task scheduler (Laravel's scheduler, cron), run by the job runner.
#
#   # config/schedule.rb
#   Facet.schedule(timezone: "Europe/Paris") do
#     every 5.minutes, CleanupJob                    # job class: enqueued
#     every 1.hour, PingJob, at: ":15"               # hh:15
#     every 10.seconds, name: "heartbeat" do         # block: runs in the runner
#       Facet.cache.increment("beats")
#     end
#     daily at: "03:00" do ... end
#     hourly ReportJob, at: 30
#     weekly DigestJob, on: :monday, at: "08:00"
#     cron "0 4 * * 1", ReportJob, args: { "kind" => "weekly" }, without_overlapping: true
#   end
#
# Guarantees:
# * At most once per tick, across restarts and crashes: before an entry
#   runs, its tick is claimed with a compare-and-set in SQLite
#   (facet_schedule). A tick missed while the runner was down is skipped,
#   not caught up (as cron).
# * Time zones: UTC unless `timezone:` (per schedule or per entry) names a
#   zone ("America/New_York", DST-aware) or a fixed offset ("+09:00").
# * without_overlapping: a job entry is not enqueued again while its
#   previous run is still queued or running (a lock released when the job
#   finishes; `expires_after:` bounds it, default 24 h).
#
# Integer helpers: `5.minutes`, `2.hours`, `1.day`, `30.seconds` (Integer
# is reopened; Spinel compiles that), or Facet.minutes(5) and friends.
class Integer
  def seconds; self; end
  def second; self; end
  def minutes; self * 60; end
  def minute; self * 60; end
  def hours; self * 3600; end
  def hour; self * 3600; end
  def days; self * 86_400; end
  def day; self * 86_400; end
  def weeks; self * 604_800; end
  def week; self * 604_800; end
end

module Facet
  def self.seconds(n); n.to_i; end
  def self.minutes(n); n.to_i * 60; end
  def self.hours(n);   n.to_i * 3600; end
  def self.days(n);    n.to_i * 86_400; end
  def self.weeks(n);   n.to_i * 604_800; end

  # A parsed five-field cron expression: minute hour day-of-month month
  # day-of-week, with *, lists, ranges, steps and names (mon, jan).
  class CronExpr
    attr_reader :source

    DOW_NAMES = { "sun" => 0, "mon" => 1, "tue" => 2, "wed" => 3, "thu" => 4, "fri" => 5, "sat" => 6 }
    MONTH_NAMES = { "jan" => 1, "feb" => 2, "mar" => 3, "apr" => 4, "may" => 5, "jun" => 6,
                    "jul" => 7, "aug" => 8, "sep" => 9, "oct" => 10, "nov" => 11, "dec" => 12 }

    def initialize(source)
      @source = source
      f = source.strip.split(/\s+/)
      raise Error, "cron: expected 5 fields in #{source.inspect}" unless f.size == 5
      @min = CronExpr.field(f[0].to_s, 0, 59, {})
      @hour = CronExpr.field(f[1].to_s, 0, 23, {})
      @dom = CronExpr.field(f[2].to_s, 1, 31, {})
      @month = CronExpr.field(f[3].to_s, 1, 12, MONTH_NAMES)
      dow = CronExpr.field(f[4].to_s, 0, 7, DOW_NAMES)
      dow << 0 if dow.include?(7)
      @dow = dow
      @dom_any = f[2].to_s == "*"
      @dow_any = f[4].to_s == "*"
    end

    #: (String, Integer, Integer, Hash[String, Integer]) -> Array[Integer]
    def self.field(spec, lo, hi, names)
      out = [0]
      out.pop
      spec.split(",").each do |part|
        step = 1
        range = part
        slash = part.index("/")
        if slash
          step = part[(slash + 1)..].to_i
          range = part[0, slash].to_s
          raise Error, "cron: bad step in #{spec.inspect}" if step <= 0
        end
        a = lo
        b = hi
        if range != "*"
          dash = range.index("-")
          if dash
            a = CronExpr.value(range[0, dash].to_s, names)
            b = CronExpr.value(range[(dash + 1)..].to_s, names)
          else
            a = CronExpr.value(range, names)
            b = slash ? hi : a
          end
        end
        raise Error, "cron: #{part.inspect} out of range #{lo}-#{hi}" if a < lo || b > hi || a > b
        v = a
        while v <= b
          out << v unless out.include?(v)
          v += step
        end
      end
      out
    end

    def self.value(s, names)
      n = names[s.downcase]
      return n unless n.nil?
      raise Error, "cron: bad value #{s.inspect}" unless s.match?(/\A\d+\z/)
      s.to_i
    end

    # `local` is seconds since the epoch, shifted to the zone's wall clock.
    #: (Integer) -> bool
    def match?(local)
      t = Time.at(local).utc
      return false unless @min.include?(t.min) && @hour.include?(t.hour) && @month.include?(t.month)
      dom_ok = @dom.include?(t.day)
      dow_ok = @dow.include?(t.wday)
      # Vixie cron: when both day fields are restricted, either may match.
      if @dom_any || @dow_any
        dom_ok && dow_ok
      else
        dom_ok || dow_ok
      end
    end

    #: (Integer) -> bool
    def day_match?(local)
      t = Time.at(local).utc
      return false unless @month.include?(t.month)
      dom_ok = @dom.include?(t.day)
      dow_ok = @dow.include?(t.wday)
      @dom_any || @dow_any ? dom_ok && dow_ok : dom_ok || dow_ok
    end

    #: (Integer) -> bool
    def hour_match?(local)
      @hour.include?(Time.at(local).utc.hour)
    end
  end

  class ScheduleEntry
    attr_reader :name, :interval, :offset, :cron, :job, :args, :block, :tz, :without_overlapping, :expires_after

    def initialize(name, interval, offset, cron, job, args, block, tz, without_overlapping, expires_after)
      @name = name
      @interval = interval
      @offset = offset
      @cron = cron
      @job = job
      @args = args
      @block = block
      @tz = tz
      @without_overlapping = without_overlapping
      @expires_after = expires_after
    end

    def cron?
      !@cron.nil?
    end

    def describe
      c = @cron
      c.nil? ? "every #{@interval}s" + (@offset > 0 ? " +#{@offset}s" : "") : "cron #{c.source}"
    end
  end

  SCHEDULE = []

  # The `Facet.schedule do ... end` DSL.
  class ScheduleBuilder
    def initialize(tz)
      @tz = tz
    end

    def timezone(tz)
      @tz = tz.to_s
    end

    # every 5.minutes, CleanupJob / every 1.hour, at: ":15" do ... end
    def every(seconds, job = nil, at: nil, args: {}, name: nil, timezone: nil, without_overlapping: false,
              expires_after: 86_400, &block)
      n = seconds.to_i
      raise Error, "schedule: interval must be positive" if n <= 0
      add(name, n, Scheduler.parse_at(at.to_s), nil, job, args, block, timezone, without_overlapping, expires_after, "every #{n}")
    end

    def cron(expr, job = nil, args: {}, name: nil, timezone: nil, without_overlapping: false, expires_after: 86_400, &block)
      add(name, 0, 0, CronExpr.new(expr.to_s), job, args, block, timezone, without_overlapping, expires_after, "cron #{expr}")
    end

    def every_minute(job = nil, args: {}, name: nil, timezone: nil, without_overlapping: false, expires_after: 86_400, &block)
      cron("* * * * *", job, args: args, name: name, timezone: timezone, without_overlapping: without_overlapping,
                             expires_after: expires_after, &block)
    end

    # hourly at: 15 (or ":15")
    def hourly(job = nil, at: 0, args: {}, name: nil, timezone: nil, without_overlapping: false, expires_after: 86_400, &block)
      m = at.to_s.delete_prefix(":").to_i
      cron("#{m} * * * *", job, args: args, name: name, timezone: timezone, without_overlapping: without_overlapping,
                              expires_after: expires_after, &block)
    end

    # daily at: "03:00"
    def daily(job = nil, at: "00:00", args: {}, name: nil, timezone: nil, without_overlapping: false, expires_after: 86_400, &block)
      hm = Scheduler.hour_min(at.to_s)
      cron("#{hm[1]} #{hm[0]} * * *", job, args: args, name: name, timezone: timezone,
                                           without_overlapping: without_overlapping, expires_after: expires_after, &block)
    end

    # weekly on: :monday, at: "08:00"
    def weekly(job = nil, on: :sunday, at: "00:00", args: {}, name: nil, timezone: nil, without_overlapping: false,
               expires_after: 86_400, &block)
      hm = Scheduler.hour_min(at.to_s)
      cron("#{hm[1]} #{hm[0]} * * #{on.to_s[0, 3]}", job, args: args, name: name, timezone: timezone,
                                                         without_overlapping: without_overlapping, expires_after: expires_after, &block)
    end

    # monthly on: 1, at: "00:00"
    def monthly(job = nil, on: 1, at: "00:00", args: {}, name: nil, timezone: nil, without_overlapping: false,
                expires_after: 86_400, &block)
      hm = Scheduler.hour_min(at.to_s)
      cron("#{hm[1]} #{hm[0]} #{on.to_i} * *", job, args: args, name: name, timezone: timezone,
                                                without_overlapping: without_overlapping, expires_after: expires_after, &block)
    end

    private

    def add(name, interval, offset, cron, job, args, block, timezone, overlap, expires, desc)
      raise Error, "schedule: give a job class or a block (#{desc})" if job.nil? && block.nil?
      target = job.nil? ? "block" : job.name.to_s
      tz = timezone.nil? ? @tz : timezone.to_s
      n = name.nil? ? "#{desc} #{target}" + (offset > 0 ? " at+#{offset}" : "") + (tz == "UTC" ? "" : " #{tz}") : name.to_s
      n += " ##{SCHEDULE.size}" if SCHEDULE.any? { |e| e.name == n }
      SCHEDULE << ScheduleEntry.new(n, interval, offset, cron, job, args, block, tz, overlap == true, expires.to_i)
    end
  end

  def self.schedule(timezone: nil, &block)
    tz = timezone.nil? ? (ENV["FACET_SCHEDULE_TZ"] || "UTC") : timezone.to_s
    ScheduleBuilder.new(tz).instance_eval(&block)
    Scheduler.install
  end

  module Scheduler
    $facet_schedule_installed = false
    $facet_schedule_next_ms = 0
    $facet_schedule_tick = 0
    SEEN = { "" => 0 }

    def self.install
      return if $facet_schedule_installed
      $facet_schedule_installed = true
      RUNNER_HOOKS << proc { Scheduler.tick }
    end

    # The tick of the entry now running (seconds since the epoch, UTC).
    def self.current_tick
      $facet_schedule_tick
    end

    # ":15" -> 900; "03:00" -> 10800; "" -> 0
    def self.parse_at(s)
      return 0 if s.empty?
      return s.delete_prefix(":").to_i * 60 if s.start_with?(":")
      hm = hour_min(s)
      hm[0] * 3600 + hm[1] * 60
    end

    def self.hour_min(s)
      parts = s.split(":")
      h = parts[0].to_i
      m = parts[1].to_i
      raise Error, "schedule: bad time #{s.inspect}" if h < 0 || h > 23 || m < 0 || m > 59
      [h, m]
    end

    # Seconds east of UTC for a zone at instant `t`: "UTC", "+09:00",
    # "-0530", or a tz database name (DST-aware, via the C library).
    #: (String, Integer) -> Integer
    def self.utc_offset(tz, t)
      return 0 if tz.empty? || tz == "UTC" || tz == "Etc/UTC" || tz == "GMT"
      m = tz.match(/\A([+-])(\d\d):?(\d\d)\z/)
      if m
        off = m[2].to_i * 3600 + m[3].to_i * 60
        return m[1] == "-" ? -off : off
      end
      old = ENV["TZ"]
      ENV["TZ"] = tz
      off = Time.at(t).localtime.utc_offset
      if old.nil?
        ENV.delete("TZ")
      else
        ENV["TZ"] = old
      end
      off
    end

    def self.setup!
      DB.execute("CREATE TABLE IF NOT EXISTS facet_schedule (name TEXT PRIMARY KEY, last_tick INTEGER NOT NULL DEFAULT 0, " \
                 "last_run_at INTEGER, runs INTEGER NOT NULL DEFAULT 0, last_error TEXT)")
    end

    # The tick due now for an entry, or 0.
    #: (Facet::ScheduleEntry, Integer) -> Integer
    def self.due_tick(e, now)
      off = utc_offset(e.tz, now)
      c = e.cron
      if c
        minute = now - now % 60
        return c.match?(minute + off) ? minute : 0
      end
      iv = e.interval
      local = now + off
      tick = local - (local - e.offset) % iv - off
      grace = iv < 60 ? iv : 60
      now - tick < grace ? tick : 0
    end

    # The next run at or after `from` (for the dashboard), or 0.
    #: (Facet::ScheduleEntry, Integer) -> Integer
    def self.next_run(e, from)
      c = e.cron
      if c.nil?
        iv = e.interval
        off = utc_offset(e.tz, from)
        local = from + off
        nxt = local - (local - e.offset) % iv
        nxt += iv if nxt < local
        return nxt - off
      end
      t = from - from % 60
      t += 60 if t < from
      limit = t + 400 * 86_400
      while t < limit
        off = utc_offset(e.tz, t)
        local = t + off
        if !c.day_match?(local)
          t += 86_400 - (local % 86_400) # next local midnight
        elsif !c.hour_match?(local)
          t += 3600 - (local % 3600)
        elsif c.match?(local)
          return t
        else
          t += 60
        end
      end
      0
    end

    # Called by the job runner on every pass; does real work once a second
    # at most, and claims each due tick before running it.
    def self.tick
      now_ms = Native.facet_now_ms
      return if now_ms < $facet_schedule_next_ms
      $facet_schedule_next_ms = now_ms + 250
      setup! if SEEN[""] == 0
      SEEN[""] = 1
      now = Time.now.to_i
      SCHEDULE.each do |e|
        t = due_tick(e, now)
        next if t == 0
        seen = SEEN[e.name]
        next if !seen.nil? && seen >= t
        SEEN[e.name] = t
        next unless claim(e.name, t, now)
        run(e, t)
      end
    end

    #: (String, Integer, Integer) -> bool
    def self.claim(name, t, now)
      DB.execute("INSERT OR IGNORE INTO facet_schedule (name, last_tick, runs) VALUES (?, 0, 0)", [name])
      DB.execute("UPDATE facet_schedule SET last_tick = ?, last_run_at = ?, runs = runs + 1 WHERE name = ? AND last_tick < ?",
                 [t, now, name, t])
      DB.synchronize { DB.conn.changes } == 1
    end

    def self.run(e, t)
      $facet_schedule_tick = t
      job = e.job
      begin
        if job.nil?
          blk = e.block
          blk.call if blk
        elsif e.without_overlapping
          id = job.facet_enqueue_locked(e.args, "schedule:" + e.name, e.expires_after)
          Facet.log("schedule: #{e.name}: previous run still queued or running; skipped") if id == 0
        else
          job.perform_later(e.args)
        end
        DB.execute("UPDATE facet_schedule SET last_error = NULL WHERE name = ?", [e.name])
      rescue => err
        DB.execute("UPDATE facet_schedule SET last_error = ? WHERE name = ?", ["#{err.class}: #{err.message}", e.name])
        Facet.log_error(err, "schedule: #{e.name}")
      end
    end

    def self.status
      now = Time.now.to_i
      setup!
      rows = {}
      DB.execute("SELECT name, last_tick, last_run_at, runs, last_error FROM facet_schedule").each { |r| rows[r["name"].to_s] = r }
      SCHEDULE.map do |e|
        r = rows[e.name]
        { "name" => e.name, "schedule" => e.describe, "timezone" => e.tz,
          "target" => e.job.nil? ? "block" : e.job.name.to_s,
          "next_run_at" => next_run(e, now), "last_tick" => r.nil? ? 0 : r["last_tick"].to_i,
          "runs" => r.nil? ? 0 : r["runs"].to_i, "last_error" => r.nil? ? "" : r["last_error"].to_s }
      end
    end
  end

  class Job
    # Enqueues under a named lock that the job's completion releases
    # (overlap prevention for scheduled jobs). Answers 0 when locked.
    def self.facet_enqueue_locked(args, key, expires_after)
      return 0 unless Jobs.lock(key, Time.now.to_i + expires_after)
      id = Jobs.push(name.to_s, args, Time.now.to_i, queue_name, priority, 0)
      DB.execute("UPDATE facet_jobs SET unique_key = ? WHERE id = ?", [key, id])
      DB.execute("UPDATE facet_job_locks SET job_id = ? WHERE key = ?", [id, key])
      id
    end
  end

  class JobsController
    def facet_dashboard_extra(data)
      data["schedule"] = Scheduler.status
      data
    end
  end
end
