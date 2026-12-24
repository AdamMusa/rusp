# API resources (Laravel's JsonResource, Rails' serializers): the JSON shape
# of a model, kept apart from the model.
#
#   # app/resources/post_resource.rb
#   class PostResource < Facet::Resource
#     attributes :id, :title, :published_at
#     attribute(:author) { |post| AuthorResource.new(post.author) }
#     attribute(:comments) { |post| CommentResource.collection(post.comments) }
#     attribute(:url) { |post| "/posts/#{post.id}" }
#     attribute :body, if: ->(post) { post.published? }     # left out unless true
#   end
#
#   render json: PostResource.new(@post)                  # {"id":1,"title":...}
#   render json: PostResource.collection(@posts)          # [{...}, {...}]
#   render json: PostResource.collection(@posts, meta: @posts.pagination)   # {"data":[...],"meta":{...}}
#   render json: PostResource.new(@post, wrap: "post")    # {"post":{...}}
#
# Plain attributes are read with read_attribute (columns, `attribute`s,
# enums as stored); a block gets the record and may return any JSON value,
# another resource or a collection. The blocks are procs kept in the class
# (no method is looked up by name).
module Facet
  class ResourceField
    attr_reader :name #: String
    attr_reader :block
    attr_reader :condition

    def initialize(name, block, condition)
      @name = name
      @block = block
      @condition = condition
    end
  end

  RESOURCE_FIELDS = {} # resource class name -> [ResourceField]

  class Resource
    attr_reader :record

    def self.attributes(*names)
      list = Resource.fields_of(name.to_s)
      names.each { |n| list << ResourceField.new(n.to_s, nil, nil) }
    end

    def self.attribute(n, if: nil, &block)
      cond = binding.local_variable_get(:if)
      Resource.fields_of(name.to_s) << ResourceField.new(n.to_s, block, cond)
    end

    def self.fields_of(cname)
      l = RESOURCE_FIELDS[cname]
      if l.nil?
        l = []
        RESOURCE_FIELDS[cname] = l
      end
      l
    end

    def self.collection(records, wrap: nil, meta: nil)
      Resources.new(self, records, wrap.nil? ? "" : wrap.to_s, meta)
    end

    def initialize(record, wrap: nil)
      @record = record
      @wrap = wrap.nil? ? "" : wrap.to_s
    end

    # The fields of this class and its parents, parents' first.
    def facet_fields
      out = []
      c = self.class
      chain = []
      while c && c.name.to_s != "Facet::Resource"
        chain.unshift(c.name.to_s)
        c = c.superclass
      end
      chain.each do |n|
        l = RESOURCE_FIELDS[n]
        l.each { |f| out << f } unless l.nil?
      end
      out
    end

    def as_json(**_o)
      h = serializable_hash
      @wrap.empty? ? h : { @wrap => h }
    end

    def serializable_hash
      rec = @record
      h = {}
      return h if rec.nil?
      facet_fields.each do |f|
        cond = f.condition
        next if !cond.nil? && !cond.call(rec)
        blk = f.block
        v = blk.nil? ? rec.read_attribute(f.name) : blk.call(rec)
        h[f.name] = Resource.plain(v)
      end
      h
    end

    # Resources and collections inside a value become Hashes and Arrays.
    def self.plain(v)
      return v.as_json if v.is_a?(Resource) || v.is_a?(Resources)
      return v.map { |x| Resource.plain(x) } if v.is_a?(Array)
      v
    end

    def to_json(*_a)
      JSON.generate(as_json)
    end
  end

  class Resources
    def initialize(klass, records, wrap, meta)
      @klass = klass
      @records = records
      @wrap = wrap
      @meta = meta
    end

    def as_json(**_o)
      list = @records.to_a.map { |r| @klass.new(r).serializable_hash }
      meta = @meta
      return { "data" => list, "meta" => meta } unless meta.nil?
      @wrap.empty? ? list : { @wrap => list }
    end

    def to_json(*_a)
      JSON.generate(as_json)
    end
  end
end
