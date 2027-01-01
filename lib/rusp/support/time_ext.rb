# ActiveSupport's time conveniences, as plain reopened core classes, loaded
# by `rusp build` only when the app uses them (gen_uses_time_ext?):
#
#   Time.current, Date.current              # now and today (in config.time_zone: the process's TZ)
#   Time.zone.now / .today / .parse / .at / .local / .name
#   5.minutes.ago, 2.days.from_now, 3.hours.since(t), 1.month.ago
#   t.beginning_of_day / end_of_day / beginning_of_week / beginning_of_month / end_of_year ...
#   t.ago(60), t.since(60), d.beginning_of_month, d.end_of_month
#
# Durations are Integer seconds (5.minutes is 300): a month is 30.436875
# days and a year 365.2425, ActiveSupport's lengths for them as numbers
# (ActiveSupport itself moves 1.month.ago by calendar month).
require "date"
require "time"
require_relative "core_ext"

module Rusp
  # Time.zone: the app's zone (config.time_zone sets the process's TZ).
  class TimeZone
    def name; ENV["TZ"].to_s.empty? ? "UTC" : ENV["TZ"].to_s; end
    def now; Time.now; end
    def today; Date.today; end
    def parse(s); s.nil? || s.to_s.strip.empty? ? nil : Time.parse(s.to_s); end
    def at(n); Time.at(n); end
    def local(*args); Time.local(*args); end
    def utc_offset; Time.now.utc_offset; end
    def to_s; name; end
  end

  TIME_ZONE = TimeZone.new
end

class Time
  def self.current; now; end
  def self.zone; Rusp::TIME_ZONE; end

  def ago(secs); self - secs; end
  def since(secs); self + secs; end
  def beginning_of_day; Time.local(year, month, day); end
  def end_of_day; Time.local(year, month, day, 23, 59, 59) + 0.999999; end
  def beginning_of_hour; Time.local(year, month, day, hour); end
  def end_of_hour; Time.local(year, month, day, hour, 59, 59) + 0.999999; end
  # weeks start on Monday, as ActiveSupport's default
  def beginning_of_week; (self - ((wday + 6) % 7) * 86_400).beginning_of_day; end
  def end_of_week; (beginning_of_week + 6 * 86_400).end_of_day; end
  def beginning_of_month; Time.local(year, month, 1); end
  def end_of_month; Time.local(year, month, Date.new(year, month, -1).day, 23, 59, 59) + 0.999999; end
  def beginning_of_year; Time.local(year, 1, 1); end
  def end_of_year; Time.local(year, 12, 31, 23, 59, 59) + 0.999999; end
  def yesterday; self - 86_400; end
  def tomorrow; self + 86_400; end
end

class Date
  def self.current; today; end
  def self.yesterday; today - 1; end
  def self.tomorrow; today + 1; end

  def beginning_of_month; Date.new(year, month, 1); end
  def end_of_month; Date.new(year, month, -1); end
  def beginning_of_week; self - ((wday + 6) % 7); end
  def end_of_week; beginning_of_week + 6; end
  def beginning_of_year; Date.new(year, 1, 1); end
  def end_of_year; Date.new(year, 12, 31); end
  def beginning_of_day; Time.local(year, month, day); end
  def end_of_day; Time.local(year, month, day, 23, 59, 59) + 0.999999; end
  def yesterday; self - 1; end
  def tomorrow; self + 1; end
end

class Integer
  def months; self * 2_629_746; end
  def month; self * 2_629_746; end
  def years; self * 31_556_952; end
  def year; self * 31_556_952; end
  def ago(from = nil); (from.nil? ? Time.now : from) - self; end
  def from_now; Time.now + self; end
  def since(from = nil); (from.nil? ? Time.now : from) + self; end
  def after(from = nil); (from.nil? ? Time.now : from) + self; end
  def before(from = nil); (from.nil? ? Time.now : from) - self; end
  def in_milliseconds; self * 1000; end
end
