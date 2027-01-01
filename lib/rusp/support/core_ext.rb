# The few core-class conveniences model code leans on, as plain
# reopened core classes (Spinel compiles those; nothing is defined at run
# time):
#
#   5.minutes, 2.hours, 1.day, 30.seconds        # Integer seconds
#   "".blank?, nil.present?, " x ".presence     # blank?/present?/presence
#   "<b>x</b>".html_safe                         # a Rusp::SafeString: not escaped in a page
#   { "a" => 1 }.to_json                         # Rusp::JSON.generate
module Rusp
  CORE_EXT = true
end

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
  # 2.megabytes, 512.kilobytes: sizes in bytes
  def bytes; self; end
  def byte; self; end
  def kilobytes; self * 1024; end
  def kilobyte; self * 1024; end
  def megabytes; self * 1_048_576; end
  def megabyte; self * 1_048_576; end
  def gigabytes; self * 1_073_741_824; end
  def gigabyte; self * 1_073_741_824; end
  def terabytes; self * 1_099_511_627_776; end
  def terabyte; self * 1_099_511_627_776; end
  def blank?; false; end
  def present?; true; end
  def presence; self; end
end

class Float
  def blank?; false; end
  def present?; true; end
  def presence; self; end
end

class NilClass
  def blank?; true; end
  def present?; false; end
  def presence; nil; end
end

class TrueClass
  def blank?; false; end
  def present?; true; end
  def presence; self; end
end

class FalseClass
  def blank?; true; end
  def present?; false; end
  def presence; nil; end
end

class String
  def blank?; strip.empty?; end
  def present?; !strip.empty?; end
  def presence; strip.empty? ? nil : self; end
  # "  a   b " -> "a b"
  def squish; strip.gsub(/\s+/, " "); end

  # A datetime as text (records hold "YYYY-MM-DD HH:MM:SS[.ffffff]"):
  # created_at.to_fs(:db) / to_fs -> "2026-12-26 03:56:25";
  # to_fs(:iso8601) -> "2026-12-26T03:56:25Z". Other text is returned as it is.
  def to_fs(format = :default)
    return self unless bytesize >= 19 && getbyte(4) == 45 && getbyte(13) == 58
    f = format.to_s
    return byteslice(0, 10).to_s + "T" + byteslice(11, 8).to_s + "Z" if f == "iso8601"
    byteslice(0, 19).to_s
  end
  alias to_formatted_s to_fs

  # "<b>x</b>".html_safe: written into a page as it is (Rusp::SafeString,
  # as ActiveSupport's SafeBuffer); any other String is escaped.
  def html_safe; Rusp::SafeString.new(self); end
  def html_safe?; false; end
end

class Symbol
  def blank?; to_s.empty?; end
  def present?; !to_s.empty?; end
  def presence; self; end
end

class Array
  def blank?; empty?; end
  def present?; !empty?; end
  def presence; empty? ? nil : self; end
end

class Hash
  def blank?; empty?; end
  def present?; !empty?; end
  def presence; empty? ? nil : self; end
end

# { "a" => 1 }.to_json, [1, "x"].to_json, "s".to_json ... as the json gem
# gives every core value (Rusp::JSON.generate writes them).
class Hash
  def to_json(*_a); Rusp::JSON.generate(self); end
end

class Array
  def to_json(*_a); Rusp::JSON.generate(self); end
end

class String
  def to_json(*_a); Rusp::JSON.generate(self); end
end

class Integer
  def to_json(*_a); to_s; end
end

class Float
  def to_json(*_a); Rusp::JSON.generate(self); end
end

class NilClass
  def to_json(*_a); "null"; end
end

class TrueClass
  def to_json(*_a); "true"; end
end

class FalseClass
  def to_json(*_a); "false"; end
end

class Symbol
  def to_json(*_a); Rusp::JSON.generate(name); end
end
