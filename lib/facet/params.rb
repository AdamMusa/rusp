module Facet
  # Request parameters: path params, query string and form/JSON body merged
  # into one flat String => String table. Keys may be given as Symbols or
  # Strings, as in Rails. Bracketed keys (`post[title]`) are reached with
  # `params.require(:post)`.
  class Params
    # @rbs @table: Hash[String, String]?
    # @rbs @request: Facet::Request?
    # @rbs @route_params: Hash[String, String]?

    # A fresh, typed String => String table.
    #: () -> Hash[String, String]
    def self.table
      t = { "" => "" }
      t.delete("")
      t
    end

    # Built lazily: an action that never reads params never pays for
    # parsing the query string or body.
    #: (Facet::Request?, Hash[String, String]?) -> void
    def initialize(request, route_params)
      @request = request
      @route_params = route_params
      @table = nil
    end

    #: (Hash[String, String]) -> Facet::Params
    def self.wrap(table)
      p = Params.new(nil, nil)
      p.replace_table(table)
      p
    end

    #: (Hash[String, String]) -> void
    def replace_table(t)
      @table = t
    end

    #: () -> Hash[String, String]
    def table
      t = @table
      return t if t
      r = @request
      rp = @route_params
      # Only path params: use their table as is, no copy.
      if rp && (r.nil? || (r.body.empty? && r.query_string.empty?))
        @table = rp
        return rp
      end
      t = Params.table
      if r
        body = r.body
        unless body.empty?
          ct = r.content_type
          if ct == "application/x-www-form-urlencoded"
            Params.parse_query(body, t)
          elsif ct == "application/json"
            Params.merge_json(body, t)
          end
        end
        Params.parse_query(r.query_string, t) unless r.query_string.empty?
      end
      rp.each { |k, v| t[k] = v } if rp
      @table = t
      t
    end

    #: (String, Hash[String, String]) -> void
    def self.merge_json(body, table)
      data = JSON.parse(body)
      Params.flatten_json(data, "", table) if data.is_a?(Hash)
    rescue JSON::ParserError
      raise BadRequest, "malformed JSON body"
    end

    #: (untyped) -> String?
    def [](key)
      table[Params.key_s(key)]
    end

    # Symbol#name is the Symbol's own frozen String: no allocation.
    #: (untyped) -> String
    def self.key_s(key)
      key.is_a?(Symbol) ? key.name : key.to_s
    end

    #: (untyped, String) -> String
    def []=(key, value)
      table[Params.key_s(key)] = value
    end

    def fetch(key, default = nil)
      k = Params.key_s(key)
      if table.key?(k)
        table[k]
      elsif default.nil?
        raise ParameterMissing, "param is missing or the value is empty: #{k}"
      else
        default
      end
    end

    #: (untyped) -> bool
    def key?(key)
      table.key?(Params.key_s(key))
    end
    alias has_key? key?
    alias include? key?

    def empty?
      table.empty?
    end

    def size
      table.size
    end

    def each(&block)
      table.each(&block)
    end

    def keys
      table.keys
    end

    # params.require(:post) -> the `post[...]` keys, unwrapped.
    def require(key)
      prefix = key.to_s + "["
      sub = Params.table
      table.each do |k, v|
        if k.start_with?(prefix) && k.end_with?("]")
          sub[k[prefix.length, k.length - prefix.length - 1]] = v
        end
      end
      raise ParameterMissing, "param is missing or the value is empty: #{key}" if sub.empty?
      Params.wrap(sub)
    end

    # params.permit(:title, :body) -> only those keys.
    def permit(*keys)
      out = Params.table
      keys.each do |k|
        s = k.to_s
        out[s] = table[s] if table.key?(s)
      end
      Params.wrap(out)
    end

    def slice(*keys)
      permit(*keys)
    end

    #: () -> Hash[String, String]
    def to_h
      table
    end

    def merge!(other)
      other.each { |k, v| table[k] = v }
      self
    end

    def inspect
      table.inspect
    end
    alias to_s inspect

    # Percent-decoding for query strings and form bodies ("+" is a space).
    #: (String) -> String
    def self.unescape(s)
      return s unless s.include?("%") || s.include?("+")
      out = "".b
      i = 0
      n = s.bytesize
      while i < n
        c = s.getbyte(i)
        if c == 43 # '+'
          out << " "
          i += 1
        elsif c == 37 && i + 2 < n # '%'
          hex = s.byteslice(i + 1, 2)
          if hex.match?(/\A[0-9a-fA-F]{2}\z/)
            out << hex.to_i(16).chr
            i += 3
          else
            out << "%"
            i += 1
          end
        else
          out << c.chr
          i += 1
        end
      end
      out.force_encoding(Encoding::UTF_8)
    end

    # {"post": {"title": "x"}} -> "post[title]" = "x", so params.require
    # works the same for JSON bodies as for forms. Scalars become Strings;
    # arrays stay JSON text.
    def self.flatten_json(h, prefix, table)
      h.each do |k, v|
        key = prefix.empty? ? k.to_s : "#{prefix}[#{k}]"
        if v.is_a?(Hash)
          Params.flatten_json(v, key, table)
        elsif v.is_a?(String)
          table[key] = v
        elsif v.nil?
          table[key] = ""
        elsif v.is_a?(Array)
          table[key] = JSON.generate(v)
        else
          table[key] = v.to_s
        end
      end
    end

    # Percent-encoding for path segments and query values.
    #: (String) -> String
    def self.escape(s)
      s.gsub(/[^A-Za-z0-9\-._~]/) { |c| c.bytes.map { |b| "%%%02X" % b }.join }
    end

    #: (String, Hash[String, String]) -> Hash[String, String]
    def self.parse_query(qs, into)
      return into if qs.nil? || qs.empty?
      qs.split("&").each do |pair|
        next if pair.empty?
        eq = pair.index("=")
        if eq
          into[unescape(pair[0, eq])] = unescape(pair[(eq + 1)..] || "")
        else
          into[unescape(pair)] = ""
        end
      end
      into
    end
  end
end
