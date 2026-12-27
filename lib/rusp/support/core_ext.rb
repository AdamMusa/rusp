# The few core-class conveniences model code leans on, as plain
# reopened core classes (Spinel compiles those; nothing is defined at run
# time):
#
#   5.minutes, 2.hours, 1.day, 30.seconds        # Integer seconds
#   "".blank?, nil.present?, " x ".presence     # blank?/present?/presence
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

# compact_blank: the elements (values) that are not blank? left.
class Array
  def compact_blank; reject { |x| x.respond_to?(:blank?) ? x.blank? : x.nil? }; end
end

class Hash
  def compact_blank; reject { |_k, v| v.respond_to?(:blank?) ? v.blank? : v.nil? }; end
end
