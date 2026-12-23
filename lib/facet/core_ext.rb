# The few Active Support conveniences model code leans on, as plain
# reopened core classes (Spinel compiles those; nothing is defined at run
# time):
#
#   5.minutes, 2.hours, 1.day, 30.seconds        # Integer seconds
#   "".blank?, nil.present?, " x ".presence     # blank?/present?/presence
module Facet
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
