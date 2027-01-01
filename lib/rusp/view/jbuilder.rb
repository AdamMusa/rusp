# Jbuilder templates (app/views/**/*.json.jbuilder), the JSON views of
# a scaffold and of the jbuilder gem's format:
#
#   # app/views/products/_product.json.jbuilder
#   json.extract! product, :id, :name, :price, :created_at
#   json.url product_url(product, format: :json)
#   json.reviews product.reviews, partial: "reviews/review", as: :review
#   json.owner do
#     json.name product.owner.name
#   end
#
#   # app/views/products/index.json.jbuilder
#   json.array! @products, partial: "products/product", as: :product
#
# `rusp build` compiles each template into a method of Rusp::Controller
# (cli/jbuilder.rb): `json.name value` becomes `json.set!("name", value)`,
# `json.extract! r, :a` reads r.a by name, a partial is a direct call of
# the partial's method. No method_missing and no send: Spinel compiles the
# result like any other code. `render :show` in `format.json`, a `.json`
# path or an Accept of application/json renders the template (respond_to,
# default_render: lib/rusp/controller/controller.rb).
#
# The document is built as the gem builds it: a block that sets nothing
# leaves its key out (and its element out of an array), `nil` as a
# partial's object gives [], `json.merge!` merges hashes deeply, a Time
# is written in ISO 8601 with milliseconds and extract! writes a record's
# datetime columns the same way.
module Rusp
  class Jbuilder
    def initialize
      @attrs = nil
      @blank = true # nothing set yet (the gem's BLANK)
      @ignore_nil = false
      @camel = 0 # key_format! camelize: 1 :lower, 2 :upper
    end

    # json.name value / json.set! "name", value
    def set!(key, value)
      put(key.to_s, value)
      nil
    end

    # json.name do ... end: an object under the key (left out when the
    # block sets nothing).
    def set_block!(key)
      saved = @attrs
      sblank = @blank
      @attrs = nil
      @blank = true
      yield
      v = @attrs
      b = @blank
      @attrs = saved
      @blank = sblank
      return nil if b
      k = key.to_s
      cur = current(k)
      put(k, cur.is_a?(Hash) && v.is_a?(Hash) ? deep_merge(cur, v) : v)
      nil
    end

    # json.name collection do |x| ... end: an array under the key ([] for
    # nil or an empty collection).
    def set_array!(key, coll)
      saved = @attrs
      sblank = @blank
      @attrs = nil
      @blank = true
      array!(coll) { |x| yield x }
      v = @attrs
      @attrs = saved
      @blank = sblank
      put(key.to_s, v.nil? ? [] : v)
      nil
    end

    # json.name value, partial: "p", as: :x: the partial for one record, an
    # array of them for a collection, [] for nil.
    def set_partial!(key, value)
      if value.nil?
        put(key.to_s, [])
        return nil
      end
      saved = @attrs
      sblank = @blank
      @attrs = nil
      @blank = true
      if collection?(value)
        array!(value) { |x| yield x }
      else
        yield value
      end
      v = @attrs
      b = @blank
      @attrs = saved
      @blank = sblank
      put(key.to_s, v) unless b
      nil
    end

    # json.array! collection do |x| ... end: the document (or the current
    # key's value) is an array, one element per item; an item whose block
    # sets nothing is left out.
    def array!(coll)
      arr = []
      unless coll.nil?
        coll.each do |x|
          saved = @attrs
          sblank = @blank
          @attrs = nil
          @blank = true
          yield x
          v = @attrs
          b = @blank
          @attrs = saved
          @blank = sblank
          arr << v unless b
        end
      end
      cur = @attrs
      @attrs = !@blank && cur.is_a?(Array) ? cur + arr : arr
      @blank = false
      nil
    end

    # json.array! [1, 2, 3]: the items as they are.
    def array_values!(coll)
      arr = []
      coll.each { |x| arr << x } unless coll.nil?
      cur = @attrs
      @attrs = !@blank && cur.is_a?(Array) ? cur + arr : arr
      @blank = false
      nil
    end

    # json.child! do ... end: one more element of the document's array.
    def child!
      saved = @attrs
      sblank = @blank
      @attrs = nil
      @blank = true
      yield
      v = @attrs
      b = @blank
      @attrs = saved
      @blank = sblank
      cur = @attrs
      arr = !@blank && cur.is_a?(Array) ? cur : []
      arr << (b ? {} : v)
      @attrs = arr
      @blank = false
      nil
    end

    # json.merge!({ "a" => 1 }): its pairs (hashes merged deeply), or an
    # array's items after the document's.
    def merge!(other)
      if other.is_a?(Hash)
        other.each do |k, v|
          key = k.to_s
          cur = current(key)
          put(key, cur.is_a?(Hash) && v.is_a?(Hash) ? deep_merge(cur, v) : v)
        end
      elsif other.is_a?(Array)
        array_values!(other)
      end
      nil
    end

    # json.nil! / json.null!: the document is null.
    def nil!
      @attrs = nil
      @blank = false
      nil
    end

    def null!
      nil!
    end

    # json.ignore_nil!: nil values are left out.
    def ignore_nil!(value = true)
      @ignore_nil = value
      nil
    end

    # json.key_format! camelize: :lower ("first_name" -> "firstName";
    # :upper -> "FirstName").
    def key_format!(camelize: nil)
      @camel = camelize.nil? ? 0 : (camelize.to_s == "upper" ? 2 : 1)
      nil
    end

    # json.cache! key do ... end (no fragment cache for JSON yet: the block runs)
    def cache!(key = nil, **_opts)
      yield
      nil
    end

    def cache_if!(cond, key = nil, **_opts)
      yield
      nil
    end

    # The document as JSON text ({} when nothing was set).
    #: () -> String
    def target!
      return "{}" if @blank
      JSON.generate(@attrs)
    end

    def attributes!
      @attrs
    end

    # Is `v` a collection (an Array; with the ORM, a relation too: the
    # build's views reopen this class)?
    def collection?(v)
      v.is_a?(Array)
    end

    # extract!'s value of attribute `name` of `obj` (`value`, what its
    # reader returned; with the ORM, a record's datetime in ISO 8601).
    def attr_value(obj, name, value)
      value
    end

    private

    def put(key, value)
      return nil if @ignore_nil && value.nil?
      h = @attrs
      if @blank || !h.is_a?(Hash)
        h = {}
        @attrs = h
        @blank = false
      end
      h[format_key(key)] = value.is_a?(Time) ? value.utc.strftime("%Y-%m-%dT%H:%M:%S.%3NZ") : value
      nil
    end

    # The value set under `key` so far (nil when none).
    def current(key)
      h = @attrs
      return nil if @blank || !h.is_a?(Hash)
      h[format_key(key)]
    end

    def deep_merge(a, b)
      out = {}
      a.each { |k, v| out[k] = v }
      b.each do |k, v|
        cur = out[k]
        out[k] = cur.is_a?(Hash) && v.is_a?(Hash) ? deep_merge(cur, v) : v
      end
      out
    end

    def format_key(key)
      return key if @camel == 0 || (@camel == 1 && !key.include?("_"))
      parts = key.split("_")
      out = +""
      parts.each_with_index do |p, i|
        out << (i == 0 && @camel == 1 ? p : p.capitalize)
      end
      out
    end
  end
end
