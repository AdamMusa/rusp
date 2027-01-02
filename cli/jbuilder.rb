# Jbuilder templates (app/views/**/*.json.jbuilder) compiled into methods
# of Rusp::Controller, over Rusp::Jbuilder (lib/rusp/view/jbuilder.rb),
# one line for one line (a refusal names the template's own line):
#
#   json.extract! product, :id, :name     __jo = product; json.set!("id", json.attr_value(__jo, "id", __jo.id)); ...
#   json.(product, :id)                   (the same)
#   json.url product_url(product)         json.set!("url", product_url(product))
#   json.owner do                         json.set_block!("owner") do
#   json.tags product.tags do |t|         json.set_array!("tags", product.tags) do |t|
#   json.owner product.owner, :id, :name  json.set_partial!("owner", product.owner) { |__jo| json.set!("id", ...) ... }
#   json.author post.author, partial: "users/user", as: :user
#                                         json.set_partial!("author", post.author) { |__x| __jp_users_user(json, __x) }
#   json.array! @products, partial: "products/product", as: :product
#                                         json.array!(@products) { |__x| __jp_products_product(json, __x) }
#   json.array! @products, :id, :name     json.array!(@products) { |__jo| json.set!("id", ...); ... }
#   json.array! [1, 2]                    json.array_values!([1, 2])
#   json.partial! "products/product", product: @product
#                                         __jp_products_product(json, @product)
#   json.partial! "users/user", collection: @users, as: :user
#                                         json.array!(@users) { |__x| __jp_users_user(json, __x) }
#   json.set! :name, value / do / coll do |x|   (as json.name)
#   json.cache! message do                json.cache!(message) do
#
# A partial is a method whose parameter is its local: the partial's own
# name, or the `as:` a call gives (one method per name). Any other line
# (Ruby: if/else/end, locals, json.merge!, json.nil!) is kept.
module RuspCLI
  JBUILDER_OWN = %w[set_block! set_array! set_partial! merge! nil! null! cache! cache_if! target! attributes!
                    key_format! ignore_nil! deep_format_keys! child! array_values! attr_value collection?]

  # [views, partials] of app/views/**/*.json.jbuilder: [name, method, file].
  #: () -> Array[Array[Array[String]]]
  def self.jbuilder_files
    views = [["", "", ""]].first(0)
    partials = [["", "", ""]].first(0)
    app_glob("app/views/**/*.json.jbuilder").sort.each do |f|
      rel = app_rel(f).delete_prefix("views/").delete_suffix(".json.jbuilder")
      dir = File.dirname(rel)
      base = File.basename(rel)
      if base.start_with?("_")
        key = (dir == "." ? "" : dir + "/") + base[1..].to_s
        partials << [key, "__jp_" + method_suffix(key), f]
      else
        views << [rel, "__jv_" + method_suffix(rel), f]
      end
    end
    [views, partials]
  end

  # The methods, their dispatch (rusp_jbuilder?, rusp_jbuilder_render) and the
  # require of the builder, for tmp/rusp/views.rb ("" when the app has none).
  #: () -> String
  def self.compile_jbuilder_views
    vp = jbuilder_files
    views = vp[0]
    partials = vp[1]
    return "" if views.empty? && partials.empty?
    names = partials.map { |p| p[0].to_s }
    files = {}
    partials.each { |p| files[p[0].to_s] = p[2].to_s }
    # the partials' methods asked for: "key local" => true
    $jb_wanted = {}
    code = +"require_relative #{File.join(RUSP_HOME, "lib/rusp/view/jbuilder").dump}\n\n"
    if !app_glob("app/models/**/*.rb").empty? || !migration_files.empty?
      # with the ORM: a relation is a collection; extract! writes datetimes as JSON does
      code << "class Rusp::Jbuilder\n  def collection?(v)\n    v.is_a?(Array) || v.is_a?(Rusp::Relation)\n  end\n\n" \
              "  def attr_value(obj, name, value)\n    obj.is_a?(Rusp::Record) ? obj.rusp_json_attribute_value(name, value) : value\n  end\nend\n\n"
    end
    code << "class Rusp::Controller\n"
    views.each do |v|
      body = jbuilder_body(File.read(v[2].to_s), v[2].to_s, File.dirname(v[0].to_s), names)
      code << "  def #{v[1]}(json)\n#{body}    nil\n  end\n\n"
    end
    # each partial under the local name it is given (its own name when no
    # call gives another); a partial may ask for more
    partials.each { |p| $jb_wanted["#{p[0]} #{File.basename(p[0].to_s)}"] = true }
    done = {}
    loop do
      todo = $jb_wanted.keys.reject { |k| done[k] }
      break if todo.empty?
      todo.each do |k|
        done[k] = true
        key, local = k.split(" ", 2)
        f = files[key].to_s
        body = jbuilder_body(File.read(f), f, File.dirname(key.to_s), names)
        code << "  def #{jbuilder_method(key.to_s, local.to_s)}(json, #{local})\n#{body}    nil\n  end\n\n"
      end
    end
    code << "  def rusp_jbuilder?(name)\n"
    code << (views.empty? ? "    false\n" : "    case name\n    when #{views.map { |v| v[0].to_s.dump }.join(", ")} then true\n    else false\n    end\n")
    code << "  end\n\n  # The template's JSON text\n  #: (String) -> String\n  def rusp_jbuilder_render(name)\n    json = Rusp::Jbuilder.new\n"
    unless views.empty?
      code << "    case name\n"
      views.each { |v| code << "    when #{v[0].to_s.dump} then #{v[1]}(json)\n" }
      code << "    end\n"
    end
    code << "    json.target!\n  end\nend\n"
    code
  end

  # A template's lines as the method's body.
  #: (String, String, String, Array[String]) -> String
  def self.jbuilder_body(src, file, dir, partials)
    out = +""
    src.each_line.with_index do |l, i|
      begin
        out << "    " << jbuilder_line(l.chomp, dir, partials) << "\n"
      rescue ArgumentError => e
        die("#{file}:#{i + 1}: #{e.message}")
      end
    end
    out
  end

  # The method of partial `key` with its local named `local`.
  #: (String, String) -> String
  def self.jbuilder_method(key, local)
    m = "__jp_" + method_suffix(key)
    local == File.basename(key) ? m : "#{m}__#{local}"
  end

  # A partial's method, by the name a template gives (relative to its folder
  # when it has no slash), its local named `local`
  # (the partial's own name when nil).
  #: (String, String, Array[String], String?) -> String
  def self.jbuilder_partial_method(name, dir, partials, local = nil)
    key = name.include?("/") || dir == "." ? name : "#{dir}/#{name}"
    raise ArgumentError, "no partial #{key} (app/views/#{File.dirname(key)}/_#{File.basename(key)}.json.jbuilder)" unless partials.include?(key)
    l = local.nil? || local.empty? ? File.basename(key) : local
    $jb_wanted["#{key} #{l}"] = true
    jbuilder_method(key, l)
  end

  # `:a, :b` (the arguments) -> json.set! of each, read off `obj`.
  #: (String, Array[String]) -> String
  def self.jbuilder_extract(obj, attrs)
    attrs.map do |a|
      n = a.strip.match(/\A:(\w+[?!]?)\z|\A["'](\w+[?!]?)["']\z/)
      raise ArgumentError, "extract! takes attribute names (:name), not #{a.strip}" if n.nil?
      name = (n[1] || n[2]).to_s
      "json.set!(#{name.dump}, json.attr_value(#{obj}, #{name.dump}, #{obj}.#{name}))"
    end.join("; ")
  end

  # The arguments of a call, split at the commas outside brackets and
  # strings.
  #: (String) -> Array[String]
  def self.jbuilder_args(s)
    out = [""].first(0)
    depth = 0
    quote = ""
    cur = +""
    i = 0
    while i < s.length
      ch = s[i].to_s
      if !quote.empty?
        cur << ch
        if ch == "\\"
          cur << s[i + 1].to_s
          i += 1
        elsif ch == quote
          quote = ""
        end
      elsif ch == "\"" || ch == "'"
        quote = ch
        cur << ch
      elsif "([{".include?(ch)
        depth += 1
        cur << ch
      elsif ")]}".include?(ch)
        depth -= 1
        cur << ch
      elsif ch == "," && depth == 0
        out << cur.strip
        cur = +""
      else
        cur << ch
      end
      i += 1
    end
    out << cur.strip unless cur.strip.empty?
    out
  end

  # [positional, keyword pairs] of split arguments (`name: value`, not `A::B`).
  #: (Array[String]) -> Array[untyped]
  def self.jbuilder_split(args)
    pos = [""].first(0)
    kw = {}
    args.each do |a|
      if (m = a.match(/\A(\w+):(?!:)\s*(.*)\z/m))
        kw[m[1].to_s] = m[2].to_s.strip
      elsif (m = a.match(/\A:(\w+)\s*=>\s*(.*)\z/m))
        kw[m[1].to_s] = m[2].to_s.strip
      else
        pos << a
      end
    end
    [pos, kw]
  end

  # A symbol literal's name (`:user` -> "user"), else "".
  #: (String?) -> String
  def self.jbuilder_sym(s)
    m = s.to_s.strip.match(/\A:(\w+)\z|\A["'](\w+)["']\z/)
    m.nil? ? "" : (m[1] || m[2]).to_s
  end

  # A string literal's text, else nil.
  #: (String?) -> String?
  def self.jbuilder_str(s)
    m = s.to_s.strip.match(/\A["']([^"'#]+)["']\z/)
    m.nil? ? nil : m[1].to_s
  end

  # json.partial! "p", note: @note / partial: "p", collection: c, as: :x / locals: { note: n }
  #: (Array[String], Hash[String, String], String, String, Array[String]) -> String
  def self.jbuilder_partial_call(pos, kw, ind, dir, partials)
    name = jbuilder_str(pos[0] || kw["partial"])
    raise ArgumentError, "json.partial! needs the partial's name as a string literal" if name.nil?
    as = jbuilder_sym(kw["as"])
    locals = kw.reject { |k, _| %w[partial as collection object locals cached].include?(k) }
    if kw["locals"]
      inner = kw["locals"].to_s.strip.delete_prefix("{").delete_suffix("}")
      jbuilder_split(jbuilder_args(inner))[1].each { |k, v| locals[k] = v }
    end
    if kw.key?("collection")
      m = jbuilder_partial_method(name, dir, partials, as.empty? ? nil : as)
      return "#{ind}json.array!(#{kw["collection"]}) { |__x| #{m}(json, __x) }"
    end
    if kw.key?("object")
      local = as.empty? ? File.basename(name) : as
      raise ArgumentError, "partial locals other than #{local} (#{locals.keys.join(", ")}) are not supported" unless locals.empty?
      return "#{ind}#{jbuilder_partial_method(name, dir, partials, local)}(json, #{kw["object"]})"
    end
    if locals.size != 1
      raise ArgumentError, "json.partial! \"#{name}\" takes one local (the partial's object), not #{locals.size} (#{locals.keys.join(", ")})"
    end
    local, value = locals.first
    "#{ind}#{jbuilder_partial_method(name, dir, partials, local)}(json, #{value})"
  end

  # One line of a template.
  #: (String, String, Array[String]) -> String
  def self.jbuilder_line(line, dir, partials)
    code = gen_strip_comment(line)
    ind = code[/\A\s*/].to_s
    s = code.strip
    return line unless s.start_with?("json.")
    # json.(product, :id, :name)
    if (m = s.match(/\Ajson\.\((.*)\)\z/))
      a = jbuilder_args(m[1].to_s)
      return "#{ind}__jo = #{a[0]}; #{jbuilder_extract("__jo", a[1..].to_a)}"
    end
    m = s.match(/\Ajson\.([a-z_]\w*[?!]?)(.*)\z/)
    return line if m.nil?
    meth = m[1].to_s
    rest = m[2].to_s.strip
    # a block opener at the end: `do` or `do |x|`
    blk = ""
    if (b = rest.match(/(?:\A|\s)do\s*(\|[^|]*\|)?\z/))
      blk = b[1].to_s.empty? ? "do" : "do #{b[1]}"
      rest = rest[0...b.begin(0)].to_s.strip
    end
    # a trailing `if cond` / `unless cond` stays after the compiled call
    mod = ""
    if blk.empty? && (t = jbuilder_modifier(rest))
      mod = " " + rest[t..].to_s.strip
      rest = rest[0...t].to_s.strip
    end
    rest = rest[1..-2].to_s if rest.start_with?("(") && rest.end_with?(")") && jbuilder_args(rest).size == 1
    return line if JBUILDER_OWN.include?(meth) && meth != "cache!" && meth != "cache_if!"
    out = jbuilder_call(meth, rest, blk, ind, dir, partials)
    out.empty? || mod.empty? ? out : out + mod
  end

  # Where a trailing ` if ` / ` unless ` modifier starts in `s` (outside
  # brackets and strings), else nil.
  #: (String) -> Integer?
  def self.jbuilder_modifier(s)
    depth = 0
    quote = ""
    i = 0
    while i < s.length
      ch = s[i].to_s
      if !quote.empty?
        if ch == "\\"
          i += 1
        elsif ch == quote
          quote = ""
        end
      elsif ch == "\"" || ch == "'"
        quote = ch
      elsif "([{".include?(ch)
        depth += 1
      elsif ")]}".include?(ch)
        depth -= 1
      elsif depth == 0 && ch == " " && (s[i + 1, 3] == "if " || s[i + 1, 7] == "unless ")
        return i
      end
      i += 1
    end
    nil
  end

  # The compiled call of `json.<meth> <rest>` (blk: its block opener, or "").
  #: (String, String, String, String, String, Array[String]) -> String
  def self.jbuilder_call(meth, rest, blk, ind, dir, partials)
    args = jbuilder_args(rest)
    pos, kw = jbuilder_split(args)
    case meth
    when "cache!", "cache_if!"
      return "#{ind}json.#{meth}(#{rest}) #{blk}".rstrip
    when "extract!"
      return "#{ind}__jo = #{pos[0]}; #{jbuilder_extract("__jo", pos[1..].to_a)}"
    when "partial!"
      return jbuilder_partial_call(pos, kw, ind, dir, partials)
    when "array!"
      coll = pos[0].to_s
      if kw.key?("partial")
        name = jbuilder_str(kw["partial"])
        raise ArgumentError, "json.array!'s partial: needs a string literal" if name.nil?
        as = jbuilder_sym(kw["as"])
        return "#{ind}json.array!(#{coll}) { |__x| #{jbuilder_partial_method(name, dir, partials, as.empty? ? nil : as)}(json, __x) }"
      end
      return "#{ind}json.array!(#{coll}) #{blk}" unless blk.empty?
      return "#{ind}json.array!(#{coll}) { |__jo| #{jbuilder_extract("__jo", pos[1..].to_a)} }" if pos.size > 1
      return "#{ind}json.array_values!(#{coll.empty? ? "[]" : coll})"
    when "set!"
      # json.set! :name, ... as json.name ...
      raise ArgumentError, "json.set! needs a key" if pos.empty?
      key = jbuilder_sym(pos[0])
      keycode = key.empty? ? "(#{pos[0]}).to_s" : key.dump
      return jbuilder_key_line(ind, keycode, pos[1..].to_a, kw, blk, dir, partials)
    end
    jbuilder_key_line(ind, meth.dump, pos, kw, blk, dir, partials)
  end

  # `json.<key> ...` (keycode: the key as Ruby code) with its arguments.
  #: (String, String, Array[String], Hash[String, String], String, String, Array[String]) -> String
  def self.jbuilder_key_line(ind, keycode, pos, kw, blk, dir, partials)
    if blk == "do" && pos.empty?
      return "#{ind}json.set_block!(#{keycode}) do"
    end
    unless blk.empty?
      raise ArgumentError, "a block over a collection needs its value (json.key collection do |x|)" if pos.empty?
      return "#{ind}json.set_array!(#{keycode}, #{pos[0]}) #{blk}"
    end
    if kw.key?("partial")
      name = jbuilder_str(kw["partial"])
      raise ArgumentError, "partial: needs a string literal" if name.nil?
      as = jbuilder_sym(kw["as"])
      m = jbuilder_partial_method(name, dir, partials, as.empty? ? nil : as)
      return "#{ind}json.set_partial!(#{keycode}, #{pos[0] || "nil"}) { |__x| #{m}(json, __x) }"
    end
    if pos.size > 1
      # json.owner product.owner, :id, :name: those attributes, of one object or each of a collection
      return "#{ind}json.set_partial!(#{keycode}, #{pos[0]}) { |__jo| #{jbuilder_extract("__jo", pos[1..].to_a)} }"
    end
    if pos.empty? && !kw.empty?
      # json.name a: 1, b: 2: a Hash
      return "#{ind}json.set!(#{keycode}, { #{kw.map { |k, v| "#{k.dump} => #{v}" }.join(", ")} })"
    end
    # json.name (no value) sets nothing, as the gem does
    return "" if pos.empty?
    "#{ind}json.set!(#{keycode}, #{pos[0]})"
  end
end
