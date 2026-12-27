module Rusp
  # Request parameters: path params, query string and form/JSON body merged
  # into one flat String => String table. Keys may be given as Symbols or
  # Strings. Bracketed keys (`post[title]`) are reached with
  # `params.require(:post)`.
  class Params
    # @rbs @table: Hash[String, String]?
    # @rbs @request: Rusp::Request?
    # @rbs @route_params: Hash[String, String]
    # @rbs @file_keys: Array[String]?
    # @rbs @file_vals: Array[Rusp::UploadedFile]?
    # @rbs @permitted: bool

    #: () -> Hash[String, String]
    def self.typed_empty
      t = { "" => "" }
      t.delete("")
      t
    end

    # Never written to: Params.table copies it.
    EMPTY_TABLE = Params.typed_empty

    # A fresh, typed String => String table. (A copy of an empty typed
    # table: building one from a literal and deleting its key hashed and
    # stored a String twice, for every table.)
    #: () -> Hash[String, String]
    def self.table
      EMPTY_TABLE.dup
    end

    # The route params of a route without dynamic segments. Shared and
    # never written to: Params#table copies it before anything can.
    NONE = Params.table

    # Built lazily: an action that never reads params never pays for
    # parsing the query string or body.
    # (nil route params mean none; the framework passes NONE, which keeps
    # the table typed.)
    #: (Rusp::Request?, Hash[String, String]?) -> void
    def initialize(request, route_params)
      @request = request
      @route_params = route_params.nil? ? NONE : route_params
      @table = nil
      @file_keys = nil
      @file_vals = nil
      @permitted = false
    end

    # Strong parameters: only the result of `permit` (or a
    # table marked with `permit!`) may be mass-assigned to a record
    # (`Model.new(params.require(:user))` raises ForbiddenAttributesError,
    # so a client cannot write `admin`, `id` or `type` by adding fields).
    #: () -> bool
    def permitted?
      @permitted
    end

    # Every key may be assigned (only for tables the app built itself).
    def permit!
      @permitted = true
      self
    end

    # Params over a table from elsewhere (a WebSocket message, a live
    # view event). The entries are copied into a typed String => String
    # table: an untyped Hash reaching @table would make every request's
    # params a boxed, dynamically dispatched Hash.
    def self.wrap(table)
      t = Params.table
      ks = table.keys
      i = 0
      while i < ks.size
        k = ks[i]
        t["#{k}"] = "#{table[k]}" # interpolation: always a String
        i += 1
      end
      p = Params.new(nil, NONE)
      p.replace_table(t)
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
      if !rp.equal?(NONE) && (r.nil? || (r.body.empty? && r.query_string.empty?))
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
          elsif ct == "multipart/form-data"
            t.merge!(r.multipart.fields)
          end
        end
        Params.parse_query(r.query_string, t) unless r.query_string.empty?
      end
      t.merge!(rp) unless rp.empty?
      @table = t
      t
    end

    # Parameters one request may carry (query + body), capped: Spinel's
    # String hash is not
    # seeded, so a request of colliding keys (easy to make) would cost a
    # walk of the whole cluster per key -- quadratic (hash flooding).
    MAX_PARAMS = (ENV["RUSP_MAX_PARAMS"] || "1000").to_i

    # A form or query value that decodes to exactly NULL (the JSON-null
    # marker) is kept as this instead: only a JSON body may produce nil,
    # never a URL (find_by(token: params[:t]) with ?t=%00null would match
    # the rows whose token IS NULL).
    NULL_TEXT = "\uFFFDnull"

    #: (String, Hash[String, String]) -> void
    def self.merge_json(body, table)
      data = JSON.parse_untrusted(body)
      Params.flatten_json(data, "", table) if data.is_a?(Hash)
    rescue JSON::ParserError
      raise BadRequest, "malformed JSON body"
    end

    # JSON `null` in a request body. The table holds Strings only (a typed
    # String => String table drops anything else), so null is kept as this
    # marker: `params[:x]` answers nil for it and mass assignment writes nil.
    # (A form field cannot be null; a NUL byte followed by
    # "null" sent by hand also reads as nil.)
    NULL = "\u0000null"

    #: (untyped) -> bool
    def self.null?(v)
      v.is_a?(String) && v == NULL
    end

    #: (untyped) -> String?
    def [](key)
      v = table[Params.key_s(key)]
      v.nil? || v == NULL ? nil : v
    end

    # Symbol#name is the Symbol's own frozen String: no allocation.
    #: (untyped) -> String
    def self.key_s(key)
      return key if key.is_a?(String) # a tag test; `to_s` dispatched on the class
      key.is_a?(Symbol) ? key.name : key.to_s
    end

    #: (untyped, String) -> String
    def []=(key, value)
      table[Params.key_s(key)] = value
    end

    def fetch(key, default = nil)
      k = Params.key_s(key)
      if table.key?(k)
        v = table[k]
        v == NULL ? nil : v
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

    # params.expect(:id) -> params[:id], refused (400) when missing;
    # params.expect(post: [:title, :body]) -> params.require(:post).permit(:title, :body).
    def expect(*keys, **nested)
      unless nested.empty?
        k = nested.keys.first
        return require_key(k).permit(*nested[k].to_a)
      end
      v = self[keys.first]
      raise ParameterMissing, "param is missing or the value is empty: #{keys.first}" if v.nil? || v.to_s.empty?
      v
    end

    # params.require(:post) -> the `post[...]` keys, unwrapped
    # ("post[title]" -> "title", "post[photos][]" -> "photos[]"), files included.
    def require(key)
      require_key(key)
    end

    # (expect calls this one: a bare `require(k)` reads as loading a file.)
    def require_key(key)
      prefix = key.to_s + "["
      sub = Params.table
      table.each do |k, v|
        rel = Params.sub_key(k, prefix)
        sub[rel] = v if rel
      end
      fk = file_keys
      fv = file_vals
      skeys = [""]
      skeys.pop
      svals = fv.first(0)
      fk.each_with_index do |k, i|
        rel = Params.sub_key(k, prefix)
        next if rel.nil?
        skeys << rel
        svals << fv[i]
      end
      raise ParameterMissing, "param is missing or the value is empty: #{key}" if sub.empty? && skeys.empty?
      p = Params.wrap(sub)
      p.replace_files(skeys, svals)
      p
    end

    #: (String, String) -> String?
    def self.sub_key(k, prefix)
      return nil unless k.start_with?(prefix) && k.end_with?("]")
      rest = k[prefix.length..].to_s
      close = rest.index("]")
      return nil if close.nil? || close == 0
      rest[0, close].to_s + rest[(close + 1)..].to_s
    end

    # params.permit(:title, :body) -> only those keys (and files).
    def permit(*keys)
      out = Params.table
      names = keys.map(&:to_s)
      names.each do |s|
        out[s] = table[s] if table.key?(s)
      end
      okeys = [""]
      okeys.pop
      ovals = file_vals.first(0)
      file_keys.each_with_index do |k, i|
        base = k.delete_suffix("[]")
        next unless names.include?(base)
        okeys << k
        ovals << file_vals[i]
      end
      p = Params.wrap(out)
      p.replace_files(okeys, ovals)
      p.permit!
      p
    end

    # ---- uploaded files (multipart/form-data) ------------------------------------

    #: () -> Array[String]
    def file_keys
      k = @file_keys
      return k if k
      load_files
      @file_keys.to_a
    end

    #: () -> Array[Rusp::UploadedFile]
    def file_vals
      v = @file_vals
      return v if v
      load_files
      @file_vals.to_a
    end

    #: () -> void
    def load_files
      keys = [""]
      keys.pop
      vals = [UploadedFile.new("", "", "", nil, nil, 0)]
      vals.pop
      r = @request
      if r && !r.body.empty? && r.multipart?
        r.multipart.files.each do |f|
          keys << f.field_name
          vals << f
        end
      end
      @file_keys = keys
      @file_vals = vals
    end

    #: (Array[String], Array[Rusp::UploadedFile]) -> void
    def replace_files(keys, vals)
      @file_keys = keys
      @file_vals = vals
    end

    # params.file(:avatar) / params.require(:user).file(:avatar): the
    # upload for that field (the first one, for multiple inputs), or nil.
    #: (untyped) -> Rusp::UploadedFile?
    def file(key)
      k = Params.key_s(key)
      fk = file_keys
      fv = file_vals
      fk.each_with_index do |name, i|
        return fv[i] if name == k || name == k + "[]"
      end
      nil
    end

    # Every upload for a field: params.require(:post).files(:photos)
    # (the form names the input "post[photos][]" with `multiple`).
    #: (untyped) -> Array[Rusp::UploadedFile]
    def files(key)
      k = Params.key_s(key)
      fk = file_keys
      fv = file_vals
      out = fv.first(0)
      fk.each_with_index { |name, i| out << fv[i] if name == k || name == k + "[]" }
      out
    end

    #: () -> bool
    def files?
      !file_keys.empty?
    end

    def slice(*keys)
      permit(*keys)
    end

    # The permitted entries as a Hash. Unpermitted params refuse
    # (ForbiddenAttributesError, a 400): `Model.new(params.require(:user).to_h)`
    # used to hand every field the client sent -- admin, id, type -- to
    # mass assignment, which checks only Params. to_unsafe_h says it is meant.
    #: () -> Hash[String, String]
    def to_h
      raise ForbiddenAttributesError, "unable to convert unpermitted parameters to a Hash: use permit(...) or to_unsafe_h" unless @permitted
      table
    end

    #: () -> Hash[String, String]
    def to_unsafe_h
      table
    end

    def merge!(other)
      t = table
      other.each { |k, v| t[k.to_s] = v.to_s }
      self
    end

    def inspect
      table.inspect
    end
    alias to_s inspect

    # Percent-decoding for query strings and form bodies ("+" is a space).
    #: (String) -> String
    # (A byte test, not a regexp: a method that matches one saves and
    # restores the match registers on every call.)
    #: (Integer) -> bool
    def self.hex?(c)
      (c >= 48 && c <= 57) || (c >= 97 && c <= 102) || (c >= 65 && c <= 70)
    end

    def self.unescape(s0)
      s = s0.b # bytes: the input need not be valid UTF-8
      return s.force_encoding(Encoding::UTF_8) unless s.include?("%") || s.include?("+")
      out = "".b
      i = 0
      n = s.bytesize
      while i < n
        c = s.getbyte(i)
        if c == 43 # '+'
          out << " "
          i += 1
        elsif c == 37 && i + 2 < n # '%'
          if Params.hex?(s.getbyte(i + 1)) && Params.hex?(s.getbyte(i + 2))
            out << s.byteslice(i + 1, 2).to_i(16).chr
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
    #: (untyped, String, Hash[String, String]) -> void
    def self.flatten_json(h, prefix, table)
      h.each do |k, v|
        key = prefix.empty? ? "#{k}" : "#{prefix}[#{k}]"
        raise BadRequest, "too many parameters (limit #{MAX_PARAMS}; RUSP_MAX_PARAMS)" if table.size >= MAX_PARAMS
        if v.is_a?(Hash)
          Params.flatten_json(v, key, table)
        elsif v.nil?
          table[key] = NULL
        elsif v.is_a?(Array)
          table[key] = JSON.generate(v).to_s
        else
          table[key] = "#{v}" # interpolation: a String whatever v is
        end
      end
    end

    # Percent-encoding for path segments and query values.
    #: (String) -> String
    def self.escape(s)
      s.gsub(/[^A-Za-z0-9\-._~]/) { |c| c.bytes.map { |b| "%%%02X" % b }.join }
    end

    # Every value of a repeated field, in order (`user_ids[]=1&user_ids[]=2`
    # -> ["1", "2"]): params[:user_ids] as an Array. The
    # table keeps one value per name, so the form body (urlencoded) and the
    # query string are read again for the whole list.
    #: (untyped) -> Array[String]
    def values(key)
      k = Params.key_s(key)
      out = [""]
      out.clear
      r = @request
      if r.nil?
        v = self[k + "[]"] || self[k]
        out << v unless v.nil?
        return out
      end
      Params.collect_values(r.body, k, out) if r.content_type == "application/x-www-form-urlencoded" && !r.body.empty?
      if r.content_type == "multipart/form-data" && out.empty?
        v = self[k + "[]"] || self[k]
        out << v unless v.nil?
      end
      Params.collect_values(r.query_string, k, out) unless r.query_string.empty?
      out
    end

    #: (String, String, Array[String]) -> void
    def self.collect_values(qs, k, out)
      a = k + "[]"
      qs.b.split("&").each do |pair|
        eq = pair.index("=")
        next if eq.nil?
        name = unescape(pair[0, eq].to_s)
        next unless name == a || name == k
        v = unescape(pair[(eq + 1)..] || "")
        out << v if v.valid_encoding?
      end
    end

    #: (String, Hash[String, String]) -> Hash[String, String]
    def self.parse_query(qs, into)
      return into if qs.nil? || qs.empty?
      # Walked as bytes by offset (String methods raise on invalid UTF-8,
      # which a client may send raw): one slice per name and value and no
      # copy of a part with nothing escaped. Names or values that do not
      # decode to UTF-8 are refused: a 400, not a 500 later on.
      b = qs.b
      n = b.bytesize
      i = 0
      while i < n
        j = b.byteindex("&", i) || n
        if j > i
          raise BadRequest, "too many parameters (limit #{MAX_PARAMS}; RUSP_MAX_PARAMS)" if into.size >= MAX_PARAMS
          eq = b.byteindex("=", i)
          eq = nil if eq && eq >= j
          k = ""
          v = ""
          if eq
            k = Params.unescape_part(b, i, eq - i)
            v = Params.unescape_part(b, eq + 1, j - eq - 1)
            v = NULL_TEXT if v == NULL
          else
            k = Params.unescape_part(b, i, j - i)
          end
          raise BadRequest, "invalid UTF-8 in parameters" unless k.valid_encoding? && v.valid_encoding?
          into[k.freeze] = v # (a frozen key: the table does not copy it)
        end
        i = j + 1
      end
      into
    end

    # b[off, n] unescaped (as unescape), as a String of its own.
    #: (String, Integer, Integer) -> String
    def self.unescape_part(b, off, n)
      part = b.byteslice(off, n).to_s
      return unescape(part) if part.include?("%") || part.include?("+")
      part.force_encoding(Encoding::UTF_8)
    end
  end
end
