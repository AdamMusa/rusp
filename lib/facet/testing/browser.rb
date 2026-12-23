# System tests without a browser (Capybara's rack_test driver): drive the
# app's pages the way a user does -- visit, click links, fill in and submit
# forms -- in process, through the same request path as IntegrationTest
# (real parser, routing, sessions, the form's own CSRF token).
#
#   class SignUpTest < Facet::SystemTest
#     def test_sign_up
#       visit "/sign_up"
#       fill_in "Email address", with: "ada@example.com"
#       fill_in "user[password]", with: "password123"
#       check "Remember me"
#       select "Admin", from: "Role"
#       click_button "Sign up"
#       assert_current_path "/"
#       assert_text "Welcome"
#       within("#nav") { click_link "Settings" }
#       assert_selector "h1", text: "Settings"
#     end
#   end
#
# Fields are found by their label's text, name, id or placeholder; buttons
# by text, value, id or name; links by text, id or title. Redirects are
# followed. JavaScript does not run: what a page does in JS needs a real
# browser (links with data-turbo-method / data-method are sent with that
# verb, as Turbo would).
module Facet
  class HTMLTag
    attr_reader :name #: String
    attr_reader :attrs #: Hash[String, String]
    attr_reader :tag_open #: Integer
    attr_reader :tag_close #: Integer

    #: (String, Hash[String, String], Integer, Integer) -> void
    def initialize(name, attrs, open_at, close_at)
      @name = name
      @attrs = attrs
      @tag_open = open_at
      @tag_close = close_at
    end

    #: (String) -> String
    def [](k)
      @attrs[k].to_s
    end

    #: (String) -> bool
    def has?(k)
      @attrs.key?(k)
    end
  end

  # The start tags of an HTML document, with what lies between a tag and
  # its end tag. Enough of HTML for forms and links: no DOM, no CSS engine.
  class HTMLDoc
    VOID = %w[area base br col embed hr img input link meta source track wbr]

    attr_reader :html #: String
    attr_reader :tags #: Array[Facet::HTMLTag]

    #: (String) -> void
    def initialize(html)
      @html = html
      @tags = []
      scan
    end

    def scan
      h = @html
      n = h.length
      i = 0
      while i < n
        lt = h.index("<", i)
        break if lt.nil?
        if h[lt, 4] == "<!--"
          e = h.index("-->", lt + 4)
          i = e.nil? ? n : e + 3
          next
        end
        c = h[lt + 1].to_s
        unless c.match?(/[A-Za-z]/)
          i = lt + 1
          next
        end
        j = lt + 1
        j += 1 while j < n && h[j].to_s.match?(/[A-Za-z0-9-]/)
        name = h[lt + 1, j - lt - 1].to_s.downcase
        attrs = Params.table
        while j < n
          j += 1 while j < n && " \t\r\n/".include?(h[j].to_s)
          break if j >= n || h[j] == ">"
          ks = j
          j += 1 while j < n && !" \t\r\n=>/".include?(h[j].to_s)
          key = h[ks, j - ks].to_s.downcase
          j += 1 while j < n && " \t\r\n".include?(h[j].to_s)
          val = ""
          if j < n && h[j] == "="
            j += 1
            j += 1 while j < n && " \t\r\n".include?(h[j].to_s)
            q = h[j].to_s
            if q == "\"" || q == "'"
              e = h.index(q, j + 1)
              e = n if e.nil?
              val = h[j + 1, e - j - 1].to_s
              j = e + 1
            else
              vs = j
              j += 1 while j < n && !" \t\r\n>".include?(h[j].to_s)
              val = h[vs, j - vs].to_s
            end
          end
          attrs[key] = HTMLDoc.decode(val) unless key.empty?
        end
        stop = j < n ? j + 1 : n
        @tags << HTMLTag.new(name, attrs, lt, stop)
        if name == "script" || name == "style" || name == "textarea" || name == "title"
          e = h.index("</" + name, stop)
          i = e.nil? ? n : e
        else
          i = stop
        end
      end
    end

    #: (String) -> String
    def self.decode(s)
      return s unless s.include?("&")
      s.gsub("&lt;", "<").gsub("&gt;", ">").gsub("&quot;", "\"").gsub("&#39;", "'").gsub("&#x27;", "'")
       .gsub("&nbsp;", " ").gsub("&amp;", "&")
    end

    # Where the element's content ends (the start of its end tag), or its
    # own end for void elements and unclosed tags.
    #: (Facet::HTMLTag) -> Integer
    def content_end(tag)
      return tag.tag_close if VOID.include?(tag.name)
      depth = 1
      pos = tag.tag_close
      open_t = "<" + tag.name
      close_t = "</" + tag.name
      h = @html
      while true
        c = h.index(close_t, pos)
        return h.length if c.nil?
        o = h.index(open_t, pos)
        while o && o < c
          nxt = h[o + open_t.length].to_s
          depth += 1 if nxt == ">" || nxt == " " || nxt == "\n" || nxt == "\t" || nxt == "/"
          o = h.index(open_t, o + 1)
        end
        depth -= 1
        return c if depth == 0
        pos = c + close_t.length
      end
    end

    #: (Facet::HTMLTag) -> String
    def inner_html(tag)
      e = content_end(tag)
      @html[tag.tag_close, e - tag.tag_close].to_s
    end

    #: (Facet::HTMLTag) -> String
    def text(tag)
      Testing.page_text(inner_html(tag))
    end

    # Does `tag` match a simple selector: tag, #id, .class, [attr] or
    # [attr="v"], combined (input.big[name="q"]); no combinators.
    #: (Facet::HTMLTag, String) -> bool
    def self.matches?(tag, sel)
      s = sel.strip
      i = 0
      n = s.length
      tn = +""
      while i < n && s[i].to_s.match?(/[A-Za-z0-9*-]/)
        tn << s[i].to_s
        i += 1
      end
      return false if !tn.empty? && tn != "*" && tn.downcase != tag.name
      while i < n
        c = s[i].to_s
        if c == "#" || c == "."
          j = i + 1
          j += 1 while j < n && !"#.[".include?(s[j].to_s)
          v = s[i + 1, j - i - 1].to_s
          if c == "#"
            return false unless tag["id"] == v
          else
            return false unless tag["class"].split(" ").include?(v)
          end
          i = j
        elsif c == "["
          e = s.index("]", i)
          return false if e.nil?
          inner = s[i + 1, e - i - 1].to_s
          eq = inner.index("=")
          if eq.nil?
            return false unless tag.has?(inner.strip)
          else
            k = inner[0, eq].to_s.strip
            v = inner[(eq + 1)..].to_s.strip.delete("\"'")
            return false unless tag[k] == v
          end
          i = e + 1
        else
          return false
        end
      end
      true
    end
  end

  class IntegrationTest
    # ---- navigation ------------------------------------------------------------

    def visit(path)
      facet_browse("GET", path.to_s, "", false)
    end

    def current_path
      p = @facet_current_url.to_s
      q = p.index("?")
      q.nil? ? p : p[0, q].to_s
    end

    def current_url
      @facet_current_url.to_s
    end

    def page_html
      response.body
    end

    def click_link(locator)
      doc = facet_doc
      link = nil
      facet_scoped(doc).each do |t|
        next unless t.name == "a" && t.has?("href")
        txt = doc.text(t)
        if txt == locator || t["id"] == locator || t["title"] == locator || t["aria-label"] == locator
          link = t
          break
        end
      end
      if link.nil?
        facet_scoped(doc).each do |t|
          next unless t.name == "a" && t.has?("href")
          if doc.text(t).include?(locator)
            link = t
            break
          end
        end
      end
      raise AssertionFailed, "no link #{locator.inspect} on #{current_path}" if link.nil?
      verb = link["data-turbo-method"]
      verb = link["data-method"] if verb.empty?
      verb = verb.empty? ? "GET" : verb.upcase
      facet_browse(verb, facet_resolve(link["href"]), "", verb != "GET")
    end

    def click_button(locator = "")
      doc = facet_doc
      btn = nil
      facet_scoped(doc).each do |t|
        is_btn = (t.name == "button" && (t["type"].empty? || t["type"] == "submit")) ||
                 (t.name == "input" && (t["type"] == "submit" || t["type"] == "image"))
        next unless is_btn
        label = t.name == "button" ? doc.text(t) : t["value"]
        if locator.empty? || label == locator || t["id"] == locator || t["name"] == locator || t["value"] == locator ||
           label.include?(locator)
          btn = t
          break
        end
      end
      raise AssertionFailed, "no button #{locator.inspect} on #{current_path}" if btn.nil?
      form = facet_form_of(doc, btn)
      raise AssertionFailed, "button #{locator.inspect} is not in a form" if form.nil?
      facet_submit(doc, form, btn)
    end

    # click_link or click_button, whichever exists.
    def click_on(locator)
      doc = facet_doc
      facet_scoped(doc).each do |t|
        if t.name == "a" && t.has?("href") && doc.text(t).include?(locator)
          return click_link(locator)
        end
      end
      click_button(locator)
    end

    # ---- forms -----------------------------------------------------------------

    def fill_in(locator, with:)
      field = facet_field(locator, %w[input textarea])
      raise AssertionFailed, "#{locator.inspect} is a #{field["type"]} field: use check/choose" if %w[checkbox radio].include?(field["type"])
      facet_values[facet_key(field)] = with.to_s
    end

    def check(locator)
      field = facet_field(locator, %w[input])
      facet_values["checked|" + facet_key(field) + "|" + field["value"]] = "1"
    end

    def uncheck(locator)
      field = facet_field(locator, %w[input])
      facet_values["checked|" + facet_key(field) + "|" + field["value"]] = "0"
    end

    # A radio button: the others of its group are cleared.
    def choose(locator)
      field = facet_field(locator, %w[input])
      key = facet_key(field)
      facet_values.keys.each { |k| facet_values.delete(k) if k.start_with?("checked|" + key + "|") }
      facet_values["radio|" + key] = field["value"].empty? ? "on" : field["value"]
    end

    # select "Admin", from: "Role" (the option's text or value)
    def select(option, from:)
      doc = facet_doc
      field = facet_field(from, %w[select])
      e = doc.content_end(field)
      chosen = nil
      doc.tags.each do |t|
        next unless t.name == "option" && t.tag_open > field.tag_open && t.tag_open < e
        if doc.text(t) == option || t["value"] == option
          chosen = t
          break
        end
      end
      raise AssertionFailed, "no option #{option.inspect} in #{from.inspect}" if chosen.nil?
      facet_values[facet_key(field)] = chosen.has?("value") ? chosen["value"] : doc.text(chosen)
    end

    # Only elements inside the first match of `selector` are found by the
    # calls in the block (and assert_text/assert_selector look only there).
    def within(selector)
      doc = facet_doc
      found = nil
      doc.tags.each do |t|
        if HTMLDoc.matches?(t, selector)
          found = t
          break
        end
      end
      raise AssertionFailed, "nothing matches #{selector.inspect} on #{current_path}" if found.nil?
      old_from = @facet_scope_from
      old_to = @facet_scope_to
      @facet_scope_from = found.tag_open
      @facet_scope_to = doc.content_end(found)
      begin
        yield
      ensure
        @facet_scope_from = old_from
        @facet_scope_to = old_to
      end
    end

    # ---- assertions -------------------------------------------------------------

    def assert_text(text, msg = nil)
      t = facet_scope_text
      assert(t.include?(text.to_s), msg || "Expected #{current_path} to show #{text.to_s.inspect}.\n       Text: #{Testing.short(t)}")
    end

    def assert_no_text(text, msg = nil)
      t = facet_scope_text
      refute(t.include?(text.to_s), msg || "Expected #{current_path} not to show #{text.to_s.inspect}.")
    end

    def assert_current_path(path, msg = nil)
      want = path.to_s
      got = want.include?("?") ? current_url : current_path
      assert_equal(want, got, msg || "Expected to be on #{want}, but was on #{got}.")
    end

    def assert_selector(selector, text: nil, count: nil, msg: nil)
      n = facet_count(selector, text)
      if count.nil?
        assert(n > 0, msg || "Expected #{selector.inspect}#{text ? " with text #{text.inspect}" : ""} on #{current_path}.")
      else
        assert(n == count, msg || "Expected #{count} of #{selector.inspect}, found #{n}.")
      end
    end

    def assert_no_selector(selector, text: nil, msg: nil)
      n = facet_count(selector, text)
      assert(n == 0, msg || "Expected no #{selector.inspect}#{text ? " with text #{text.inspect}" : ""}, found #{n}.")
    end

    def assert_field(locator, with: nil)
      field = facet_field(locator, %w[input textarea select])
      return assert(true) if with.nil?
      v = facet_values[facet_key(field)]
      v = field.name == "textarea" ? HTMLDoc.decode(facet_doc.inner_html(field)) : field["value"] if v.nil?
      assert_equal(with.to_s, v.to_s, "Expected field #{locator.inspect} to hold #{with.inspect}.")
    end

    def assert_link(locator, href: nil)
      doc = facet_doc
      ok = false
      facet_scoped(doc).each do |t|
        next unless t.name == "a" && doc.text(t).include?(locator)
        ok = true if href.nil? || t["href"] == href
      end
      assert(ok, "Expected a link #{locator.inspect}#{href ? " to #{href}" : ""} on #{current_path}.")
    end

    def assert_button(locator)
      doc = facet_doc
      ok = false
      facet_scoped(doc).each do |t|
        ok = true if t.name == "button" && doc.text(t).include?(locator)
        ok = true if t.name == "input" && t["type"] == "submit" && t["value"] == locator
      end
      assert(ok, "Expected a button #{locator.inspect} on #{current_path}.")
    end

    # ---- internals ----------------------------------------------------------------

    def facet_values
      v = @facet_form_values
      if v.nil?
        v = Testing.string_table
        @facet_form_values = v
      end
      v
    end

    def facet_doc
      d = @facet_html_doc
      return d if d && d.html.equal?(response.body)
      d = HTMLDoc.new(response.body)
      @facet_html_doc = d
      d
    end

    def facet_scoped(doc)
      from = @facet_scope_from
      to = @facet_scope_to
      return doc.tags if from.nil? || to.nil?
      doc.tags.select { |t| t.tag_open >= from && t.tag_open < to }
    end

    def facet_scope_text
      from = @facet_scope_from
      to = @facet_scope_to
      html = response.body
      html = html[from, to - from].to_s if from && to
      Testing.page_text(html)
    end

    def facet_count(selector, text)
      doc = facet_doc
      n = 0
      facet_scoped(doc).each do |t|
        next unless HTMLDoc.matches?(t, selector)
        next if text && !doc.text(t).include?(text.to_s)
        n += 1
      end
      n
    end

    # A field by label text, name, id or placeholder.
    def facet_field(locator, kinds)
      doc = facet_doc
      tags = facet_scoped(doc)
      want_id = ""
      tags.each do |t|
        if t.name == "label" && doc.text(t) == locator
          want_id = t["for"]
          if want_id.empty? # <label>Text <input ...></label>
            e = doc.content_end(t)
            doc.tags.each do |x|
              return x if kinds.include?(x.name) && x.tag_open > t.tag_open && x.tag_open < e
            end
          end
          break
        end
      end
      tags.each do |t|
        next unless kinds.include?(t.name)
        next if t.name == "input" && %w[hidden submit button image reset].include?(t["type"])
        return t if (!want_id.empty? && t["id"] == want_id) || t["name"] == locator || t["id"] == locator ||
                    t["placeholder"] == locator || t["aria-label"] == locator
      end
      raise AssertionFailed, "no field #{locator.inspect} on #{current_path}"
    end

    # "<form start>|<name>": what fill_in/check remember for a field.
    def facet_key(field)
      form = facet_form_of(facet_doc, field)
      (form.nil? ? "-" : form.tag_open.to_s) + "|" + field["name"]
    end

    def facet_form_of(doc, el)
      found = nil
      doc.tags.each do |t|
        next unless t.name == "form" && t.tag_open < el.tag_open
        found = t if doc.content_end(t) > el.tag_open
      end
      found
    end

    def facet_submit(doc, form, btn)
      fkey = form.tag_open.to_s
      e = doc.content_end(form)
      pairs = [""]
      pairs.pop
      vals = facet_values
      doc.tags.each do |t|
        next unless t.tag_open > form.tag_open && t.tag_open < e
        name = t["name"]
        next if name.empty? || t.has?("disabled")
        key = fkey + "|" + name
        case t.name
        when "input"
          type = t["type"].downcase
          if %w[submit image button reset file].include?(type)
            next
          elsif type == "checkbox"
            v = t.has?("value") ? t["value"] : "on"
            o = vals["checked|" + key + "|" + t["value"]]
            on = o.nil? ? t.has?("checked") : o == "1"
            pairs << Params.escape(name) + "=" + Params.escape(v) if on
          elsif type == "radio"
            v = t.has?("value") ? t["value"] : "on"
            chosen = vals["radio|" + key]
            on = chosen.nil? ? t.has?("checked") : chosen == v
            pairs << Params.escape(name) + "=" + Params.escape(v) if on
          else
            v = vals[key]
            pairs << Params.escape(name) + "=" + Params.escape(v.nil? ? t["value"] : v)
          end
        when "textarea"
          v = vals[key]
          pairs << Params.escape(name) + "=" + Params.escape(v.nil? ? HTMLDoc.decode(doc.inner_html(t)).sub(/\A\n/, "") : v)
        when "select"
          v = vals[key]
          if v.nil?
            se = doc.content_end(t)
            first = nil
            sel = nil
            doc.tags.each do |o|
              next unless o.name == "option" && o.tag_open > t.tag_open && o.tag_open < se
              ov = o.has?("value") ? o["value"] : doc.text(o)
              first = ov if first.nil?
              sel = ov if sel.nil? && o.has?("selected")
            end
            v = sel || first || ""
          end
          pairs << Params.escape(name) + "=" + Params.escape(v.to_s)
        end
      end
      pairs << Params.escape(btn["name"]) + "=" + Params.escape(btn["value"]) unless btn["name"].empty?
      verb = form["method"].empty? ? "GET" : form["method"].upcase
      action = form["action"].empty? ? current_url : facet_resolve(form["action"])
      body = pairs.join("&")
      if verb == "GET"
        facet_browse("GET", action.split("?").first.to_s + (body.empty? ? "" : "?" + body), "", false)
      else
        facet_browse("POST", action, body, false)
      end
    end

    # "/x", "x" (relative to the current path), "http://www.example.com/x"
    def facet_resolve(href)
      h = Testing.path_of(href)
      return h if h.start_with?("/")
      return current_url if h.empty?
      base = current_path
      dir = base.end_with?("/") ? base : base[0, base.rindex("/").to_i + 1].to_s
      dir + h
    end

    # One browser step: the request, then redirects (at most 5).
    def facet_browse(verb, path, body, csrf)
      @facet_form_values = nil
      @facet_scope_from = nil
      @facet_scope_to = nil
      r = if body.empty?
            facet_request(verb, path, nil, nil, nil, csrf)
          else
            facet_request(verb, path, body, nil, nil, csrf)
          end
      @facet_current_url = path
      hops = 0
      while r.redirect? && !r.location.empty? && hops < 5
        loc = Testing.path_of(r.location)
        break unless loc.start_with?("/")
        r = facet_request("GET", loc, nil, nil, nil, false)
        @facet_current_url = loc
        hops += 1
      end
      r
    end
  end

  # Rails' name for tests that drive pages (ActionDispatch::SystemTestCase).
  class SystemTest < IntegrationTest
  end
end
