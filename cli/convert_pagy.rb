# rusp convert: Pagy's calls as Rusp's pagination (page / per on a query,
# the paginate view helper), so an app that paginated with Pagy needs no
# gem for it:
#
#   include Pagy::Backend / Frontend          (dropped)
#   @pagy, @posts = pagy(Post.all, limit: 10)  @posts = (Post.all).page(params[:page]).per(10)
#                                              @pagy = @posts
#   @pagy.pages / .count / .page / .next / .prev / .last
#                                              total_pages / total_count / current_page /
#                                              next_page / prev_page / total_pages
#   pagy_nav(@pagy), pagy_bootstrap_nav(...)   paginate(@pagy)
#
# What has no counterpart (pagy_url_for, a call over several lines, other
# options) is left as written and listed for a human.
module RuspCLI
  PAGY_METHODS = { "pages" => "total_pages", "count" => "total_count", "page" => "current_page", "next" => "next_page",
                   "prev" => "prev_page", "last" => "total_pages", "limit" => "limit_value", "items" => "limit_value" }

  $cv_pagy_limit = ""

  # Pagy's default page size: Pagy::DEFAULT[:limit] (or :items) in the
  # app's initializer, else Pagy's own 20.
  #: () -> String
  def self.convert_pagy_limit
    return $cv_pagy_limit unless $cv_pagy_limit.empty?
    $cv_pagy_limit = "20"
    Dir.glob(File.join($cv_src, "config/initializers/*.rb")).each do |f|
      File.read(f).each_line do |l|
        m = gen_strip_comment(l).match(/Pagy::DEFAULT\[:(?:limit|items)\]\s*=\s*(\d+)/)
        $cv_pagy_limit = m[1].to_s unless m.nil?
      end
    end
    $cv_pagy_limit
  end

  # An app file's Pagy calls as Rusp's pagination.
  #: (String, String) -> String
  def self.convert_pagy(src, rel)
    return src unless src.include?("pagy") || src.include?("Pagy")
    out = +""
    n = 0
    changed = 0
    src.each_line do |line|
      n += 1
      code = gen_strip_comment(line.chomp)
      if code.match?(/\A\s*include\s+Pagy::(Backend|Frontend|Method)\s*\z/)
        changed += 1
        next
      end
      m = code.match(/\A(\s*)(@?\w+)\s*,\s*(@?\w+)?\s*=\s*pagy\((.*)\)\s*\z/)
      if m
        args = convert_pagy_args(m[4].to_s)
        if args.nil?
          convert_human("#{rel}:#{n}", code.strip, "Pagy's pagy(...): write it as `records = scope.page(params[:page]).per(N)` (Rusp's pagination)")
          out << line
          next
        end
        ind = m[1].to_s
        rec = m[3].to_s
        paged = "(#{args[0]}).page(params[:page]).per(#{args[1]})"
        if rec.empty?
          out << "#{ind}#{m[2]} = #{paged}\n"
        else
          out << "#{ind}#{rec} = #{paged}\n#{ind}#{m[2]} = #{rec}\n"
        end
        changed += 1
        next
      end
      t = line.gsub(/\bpagy_(?:bootstrap_|bulma_|)nav\(/, "paginate(")
      t = t.gsub(/(@?\b\w*pagy\w*)\.(pages|count|page|next|prev|last|limit|items)\b(?![?!(])/) { "#{$1}.#{PAGY_METHODS[$2.to_s]}" }
      changed += 1 if t != line
      if (u = gen_strip_comment(t.chomp).match(/\b(pagy_\w+(?=\()|Pagy::\w+)/))
        convert_human("#{rel}:#{n}", u[1].to_s, "Pagy is gone: Rusp's pagination (paginate(records), records.current_page, next_page, total_pages) does this")
      end
      out << t
    end
    $cv_notes << "Pagy's calls as Rusp's pagination (page / per, paginate)" if changed > 0
    out
  end

  # pagy(SCOPE, limit: 10) -> [SCOPE, page size], or nil for options Rusp's
  # pagination has no counterpart for.
  #: (String) -> Array[String]?
  def self.convert_pagy_args(text)
    parts = [""].first(0)
    depth = 0
    cur = +""
    quote = ""
    text.each_char do |c|
      if !quote.empty?
        quote = "" if c == quote
      elsif c == "\"" || c == "'"
        quote = c
      elsif "([{".include?(c)
        depth += 1
      elsif ")]}".include?(c)
        depth -= 1
      elsif c == "," && depth == 0
        parts << cur.strip
        cur = +""
        next
      end
      cur << c
    end
    parts << cur.strip unless cur.strip.empty?
    return nil if parts.empty? || parts[0].to_s.empty?
    limit = convert_pagy_limit
    parts[1..].to_a.each do |p|
      m = p.match(/\A(limit|items):\s*(.+)\z/)
      if m
        limit = m[2].to_s
      elsif !p.match?(/\A(request_path|page_param):/) # (the links' path and param: Rusp's keep the request's)
        return nil
      end
    end
    [parts[0].to_s, limit]
  end
end
