# ActiveSupport's Hash and Array extensions that gems written for Rails
# call: symbolize_keys, stringify_keys and their deep_ forms, deep_merge,
# with_defaults (reverse_merge), extract! and Array#extract_options!.
# Plain reopened core classes, loaded only for an app (or a gem) whose
# code calls one of them (cli/rusp.rb), so a program that calls none
# compiles without them.
require_relative "../support/core_ext"

class Hash
  def symbolize_keys
    h = {}
    each { |k, v| h[k.respond_to?(:to_sym) ? k.to_sym : k] = v }
    h
  end

  def symbolize_keys!
    replace(symbolize_keys)
  end

  def stringify_keys
    h = {}
    each { |k, v| h[k.to_s] = v }
    h
  end

  def stringify_keys!
    replace(stringify_keys)
  end

  # Keys made Symbols all the way down, through nested Hashes and the
  # Hashes inside Arrays.
  def deep_symbolize_keys
    h = {}
    each { |k, v| h[k.respond_to?(:to_sym) ? k.to_sym : k] = Hash.rusp_deep_keys(v, true) }
    h
  end

  def deep_stringify_keys
    h = {}
    each { |k, v| h[k.to_s] = Hash.rusp_deep_keys(v, false) }
    h
  end

  def self.rusp_deep_keys(v, sym)
    if v.is_a?(Hash)
      sym ? v.deep_symbolize_keys : v.deep_stringify_keys
    elsif v.is_a?(Array)
      v.map { |x| Hash.rusp_deep_keys(x, sym) }
    else
      v
    end
  end

  # Merged, nested Hashes merged in turn (a block decides a clash of two
  # values that are not both Hashes).
  def deep_merge(other, &block)
    dup.deep_merge!(other, &block)
  end

  def deep_merge!(other, &block)
    other.each do |k, v|
      cur = self[k]
      self[k] = if cur.is_a?(Hash) && v.is_a?(Hash)
                  cur.deep_merge(v, &block)
                elsif block && key?(k)
                  block.call(k, cur, v)
                else
                  v
                end
    end
    self
  end

  # The other Hash's values for the keys this one lacks.
  def with_defaults(other)
    other.merge(self)
  end

  def with_defaults!(other)
    other.each { |k, v| self[k] = v unless key?(k) }
    self
  end

  def reverse_merge(other)
    other.merge(self)
  end

  def reverse_merge!(other)
    with_defaults!(other)
  end

  # Removes the given keys and returns them with their values.
  def extract!(*keys)
    out = {}
    keys.each { |k| out[k] = delete(k) if key?(k) }
    out
  end
end

class Array
  # The trailing options Hash of an argument list, removed ({} if none).
  def extract_options!
    last.is_a?(Hash) ? pop : {}
  end
end
