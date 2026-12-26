# Rusp::Markdown -- a small, safe Markdown renderer.
#
#   Rusp::Markdown.render("# Hello\n\nSome *text*.")   # => HTML String
#   <%= markdown(@post.body) %>                          # in a view (a SafeString)
#
#   doc = Rusp::Markdown::Document.new(source, links: { "routing.md" => "/guides/routing" },
#                                      base_url: "https://example.com/docs/", anchors: true)
#   doc.html       # the HTML
#   doc.title      # the text of the first level-1 heading ("" if none)
#   doc.headings   # [Heading(level, text, anchor, html)], in order (anchor: the id)
#
# What it renders: ATX headings (# to ######, each with a GitHub-style id,
# duplicates numbered -1, -2...), paragraphs, hard line breaks (two trailing
# spaces or a backslash), bullet and ordered lists (nested, tight or loose),
# GitHub tables with column alignment, fenced code blocks (``` or ~~~) with
# a language label (highlighted by Rusp::Highlight when it knows the
# language), indented code blocks, block quotes, horizontal rules,
# inline code, links and images (inline form), autolinks (<https://...> and
# bare http(s) URLs), *emphasis*, **strong**, ~~strikethrough~~ and
# backslash escapes.
#
# Safety: every character of the source that is not Markdown syntax is
# HTML-escaped, raw HTML included (it shows as text). Link and image URLs
# are kept only when they are relative, a fragment, or http, https or
# mailto; anything else (javascript:, data:, vbscript:...) renders the
# link's text without a link. Attribute values are escaped.
#
# Links: `links:` maps a relative target (without its #fragment) to the URL
# to use, keeping the fragment ("deploy.md#tls" -> "/guides/deploy#tls").
# Other relative targets are resolved against `base_url:` when given ("../"
# segments collapsed). `anchors: true` adds a "#" link to each heading.
#
# Plain Ruby with no reflection or regexps on the hot path, so Spinel
# compiles it to C like the rest of Rusp; `rusp build` loads it when the
# app mentions Rusp::Markdown or calls markdown(...).
require_relative "highlight"

module Rusp
  module Markdown
    # One heading of a document: its level (1-6), plain text, anchor (the
    # element's id) and inline HTML. (Not `id`: Spinel types a call whose
    # receiver it cannot see over every method of that name, and records'
    # `id` is an Integer.)
    class Heading
      attr_reader :level #: Integer
      attr_reader :text #: String
      attr_reader :anchor #: String
      attr_reader :html #: String

      #: (Integer, String, String, String) -> void
      def initialize(level, text, anchor, html)
        @level = level
        @text = text
        @anchor = anchor
        @html = html
      end
    end

    #: (String) -> String
    def self.render(source)
      Document.new(source.to_s).html
    end

    #: () -> Hash[String, String]
    def self.string_table
      h = { "" => "" }
      h.delete("")
      h
    end

    #: (String) -> String
    def self.escape(s)
      return s unless s.include?("&") || s.include?("<") || s.include?(">") || s.include?("\"") || s.include?("'")
      s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub("\"", "&quot;").gsub("'", "&#39;")
    end

    # The visible text of inline HTML this renderer produced.
    #: (String) -> String
    def self.plain_text(html)
      out = +""
      i = 0
      n = html.bytesize
      start = 0
      while i < n
        if html.getbyte(i) == 60 # <
          out << html.byteslice(start, i - start).to_s
          j = i
          j += 1 while j < n && html.getbyte(j) != 62
          i = j + 1
          start = i
        else
          i += 1
        end
      end
      out << html.byteslice(start, n - start).to_s if start < n
      out.gsub("&lt;", "<").gsub("&gt;", ">").gsub("&quot;", "\"").gsub("&#39;", "'").gsub("&amp;", "&")
    end

    # GitHub's heading ids: lower case; letters, digits, "-" and "_" kept;
    # spaces become "-"; other punctuation dropped.
    #: (String) -> String
    def self.slug(text)
      out = +""
      text.each_char do |ch|
        o = ch.ord
        if (o >= 97 && o <= 122) || (o >= 48 && o <= 57) || o == 45 || o == 95
          out << ch
        elsif o >= 65 && o <= 90
          out << (o + 32).chr
        elsif o == 32
          out << "-"
        elsif o >= 0x80 && !Markdown.unicode_punctuation?(o)
          out << ch.downcase
        end
      end
      out
    end

    #: (Integer) -> bool
    def self.unicode_punctuation?(o)
      (o >= 0x2000 && o <= 0x206F) || (o >= 0x2190 && o <= 0x21FF) || o == 0x2212 || o == 0xA0 ||
        o == 0xA7 || o == 0xA9 || o == 0xAB || o == 0xAE || o == 0xB0 || o == 0xB1 || o == 0xB6 ||
        o == 0xB7 || o == 0xBB || o == 0xBF || o == 0xD7 || o == 0xF7 || (o >= 0x3000 && o <= 0x303F)
    end

    class Document
      attr_reader :html #: String
      attr_reader :headings #: Array[Rusp::Markdown::Heading]
      attr_reader :title #: String

      #: (String, ?links: Hash[String, String]?, ?base_url: String, ?anchors: bool) -> void
      def initialize(source, links: nil, base_url: "", anchors: false)
        @links = links.nil? ? Markdown.string_table : links
        @base_url = base_url.to_s
        @anchors = anchors ? true : false
        @headings = [Heading.new(0, "", "", "")]
        @headings.pop
        @ids = { "" => 0 }
        @ids.delete("")
        @title = ""
        src = source.to_s
        src = src.gsub("\r\n", "\n") if src.include?("\r")
        src = src.gsub("\t", "    ") if src.include?("\t")
        lines = src.split("\n")
        out = +""
        blocks(lines, out, false)
        @html = out
      end

      private

      # ---- blocks ----------------------------------------------------------------

      #: (String) -> bool
      def blank?(line)
        i = 0
        n = line.bytesize
        while i < n
          b = line.getbyte(i)
          return false unless b == 32 || b == 9
          i += 1
        end
        true
      end

      #: (String) -> Integer
      def indent(line)
        i = 0
        n = line.bytesize
        i += 1 while i < n && line.getbyte(i) == 32
        i
      end

      # line without its first k spaces (fewer if it has fewer)
      #: (String, Integer) -> String
      def dedent(line, k)
        i = 0
        n = line.bytesize
        i += 1 while i < k && i < n && line.getbyte(i) == 32
        line.byteslice(i, n - i).to_s
      end

      # The fence (``` or ~~~, 3 or more) a line opens: its length, else 0.
      #: (String) -> Integer
      def fence_length(s)
        return 0 if s.bytesize < 3
        c = s.getbyte(0)
        return 0 unless c == 96 || c == 126
        k = 0
        k += 1 while k < s.bytesize && s.getbyte(k) == c
        return 0 if k < 3
        return 0 if c == 96 && s.byteslice(k, s.bytesize - k).to_s.include?("`")
        k
      end

      # Heading level of an ATX heading line (indent stripped), else 0.
      #: (String) -> Integer
      def heading_level(s)
        k = 0
        k += 1 while k < s.bytesize && s.getbyte(k) == 35
        return 0 if k == 0 || k > 6
        return k if k == s.bytesize
        b = s.getbyte(k)
        b == 32 ? k : 0
      end

      #: (String) -> bool
      def rule?(s)
        c = s.getbyte(0)
        return false unless c == 45 || c == 42 || c == 95
        count = 0
        i = 0
        while i < s.bytesize
          b = s.getbyte(i)
          if b == c
            count += 1
          elsif b != 32
            return false
          end
          i += 1
        end
        count >= 3
      end

      # A list item marker at the start of line: [indent, marker width
      # including the spaces after it, ordered? 1 : 0, start number],
      # or [] when the line does not start an item.
      #: (String) -> Array[Integer]
      def list_marker(line)
        none = [0]
        none.pop
        ind = indent(line)
        n = line.bytesize
        i = ind
        return none if i >= n
        b = line.getbyte(i)
        ordered = 0
        num = 0
        if b == 45 || b == 42 || b == 43
          i += 1
        elsif b >= 48 && b <= 57
          d = 0
          while i < n && line.getbyte(i) >= 48 && line.getbyte(i) <= 57 && d < 9
            num = num * 10 + (line.getbyte(i) - 48)
            i += 1
            d += 1
          end
          return none if i >= n
          p = line.getbyte(i)
          return none unless p == 46 || p == 41
          i += 1
          ordered = 1
        else
          return none
        end
        if i == n
          return [ind, i - ind + 1, ordered, num]
        end
        return none unless line.getbyte(i) == 32
        sp = 0
        j = i
        while j < n && line.getbyte(j) == 32
          sp += 1
          j += 1
        end
        sp = 1 if sp > 4 || j == n
        [ind, i - ind + sp, ordered, num]
      end

      # "| a | b |" -> ["a", "b"], splitting on unescaped pipes.
      #: (String) -> Array[String]
      def table_cells(line)
        s = line.strip
        s = s.byteslice(1, s.bytesize - 1).to_s if s.start_with?("|")
        s = s.byteslice(0, s.bytesize - 1).to_s if s.end_with?("|") && !s.end_with?("\\|")
        cells = [""]
        cells.pop
        cur = +""
        i = 0
        n = s.bytesize
        start = 0
        while i < n
          b = s.getbyte(i)
          if b == 92 && i + 1 < n && s.getbyte(i + 1) == 124
            cur << s.byteslice(start, i - start).to_s << "|"
            i += 2
            start = i
            next
          end
          if b == 124
            cur << s.byteslice(start, i - start).to_s
            cells << cur.strip
            cur = +""
            start = i + 1
          end
          i += 1
        end
        cur << s.byteslice(start, n - start).to_s if start < n
        cells << cur.strip
        cells
      end

      # The alignments of a delimiter row ("left", "center", "right" or ""),
      # or [] when the line is not one.
      #: (String) -> Array[String]
      def table_alignments(line)
        none = [""]
        none.pop
        return none unless line.include?("-")
        s = line.strip
        return none unless s.include?("|") || s.start_with?(":") || s.start_with?("-")
        out = [""]
        out.pop
        table_cells(line).each do |c|
          return none if c.empty?
          i = 0
          n = c.bytesize
          left = c.getbyte(0) == 58
          right = c.getbyte(n - 1) == 58
          i = 1 if left
          last = right ? n - 1 : n
          return none if i >= last
          while i < last
            return none unless c.getbyte(i) == 45
            i += 1
          end
          out << (left && right ? "center" : right ? "right" : left ? "left" : "")
        end
        out
      end

      #: (Array[String], Integer) -> bool
      def table_start?(lines, i)
        return false if i + 1 >= lines.size
        line = lines[i]
        return false unless line.include?("|")
        al = table_alignments(lines[i + 1])
        return false if al.empty?
        table_cells(line).size == al.size
      end

      # A line that starts a block other than a paragraph (ends a paragraph).
      #: (String) -> bool
      def block_start?(line)
        return false if indent(line) > 3
        s = line.lstrip
        return true if fence_length(s) > 0 || heading_level(s) > 0 || s.start_with?(">")
        return true if rule?(s)
        m = list_marker(line)
        !m.empty? && (m[2] == 0 || m[3] == 1)
      end

      #: (Array[String], String, bool) -> void
      def blocks(lines, out, tight)
        para = [""]
        para.pop
        i = 0
        n = lines.size
        while i < n
          line = lines[i]
          if blank?(line)
            flush_paragraph(para, out, tight)
            i += 1
            next
          end
          ind = indent(line)
          s = line.byteslice(ind, line.bytesize - ind).to_s
          if ind >= 4 && para.empty?
            i = code_block(lines, i, out)
            next
          end
          if ind < 4
            fl = fence_length(s)
            if fl > 0
              flush_paragraph(para, out, tight)
              i = fenced_block(lines, i, ind, fl, s, out)
              next
            end
            hl = heading_level(s)
            if hl > 0
              flush_paragraph(para, out, tight)
              heading(hl, s.byteslice(hl, s.bytesize - hl).to_s, out)
              i += 1
              next
            end
            if rule?(s)
              flush_paragraph(para, out, tight)
              out << "<hr>\n"
              i += 1
              next
            end
            if s.start_with?(">")
              flush_paragraph(para, out, tight)
              i = block_quote(lines, i, out)
              next
            end
            m = list_marker(line)
            if !m.empty? && (para.empty? || m[2] == 0 || m[3] == 1)
              flush_paragraph(para, out, tight)
              i = list(lines, i, m, out)
              next
            end
            if table_start?(lines, i)
              flush_paragraph(para, out, tight)
              i = table(lines, i, out)
              next
            end
          end
          para << line
          i += 1
        end
        flush_paragraph(para, out, tight)
      end

      #: (Array[String], String, bool) -> void
      def flush_paragraph(para, out, tight)
        return if para.empty?
        text = para.map { |l| l.lstrip }.join("\n")
        out << "<p>" unless tight
        out << inline(text.rstrip)
        out << (tight ? "\n" : "</p>\n")
        para.clear
      end

      #: (Integer, String, String) -> void
      def heading(level, raw, out)
        text = raw.strip
        # a closing run of #s (preceded by a space) is not part of the text
        j = text.bytesize
        j -= 1 while j > 0 && text.getbyte(j - 1) == 35
        if j < text.bytesize && (j == 0 || text.getbyte(j - 1) == 32)
          text = text.byteslice(0, j).to_s.rstrip
        end
        h = inline(text)
        plain = Markdown.plain_text(h)
        base = Markdown.slug(plain)
        base = "section" if base.empty?
        id = base
        k = @ids[base]
        if k.nil?
          @ids[base] = 0
        else
          k += 1
          @ids[base] = k
          id = base + "-" + k.to_s
          @ids[id] = 0
        end
        @title = plain if level == 1 && @title.empty?
        @headings << Heading.new(level, plain, id, h)
        out << "<h" << level.to_s << " id=\"" << Markdown.escape(id) << "\">" << h
        if @anchors
          out << " <a class=\"heading-anchor\" href=\"#" << Markdown.escape(id) << "\" aria-label=\"Link to this section: " <<
            Markdown.escape(plain) << "\">#</a>"
        end
        out << "</h" << level.to_s << ">\n"
      end

      #: (String, String, String) -> void
      def code_html(code, lang, out)
        if lang.empty?
          out << "<pre><code>" << Markdown.escape(code) << "</code></pre>\n"
        else
          l = Markdown.escape(lang)
          out << "<div class=\"code-block\" data-lang=\"" << l << "\"><div class=\"code-lang\">" << l <<
            "</div><pre><code class=\"language-" << l << "\">" << Highlight.html(code, lang) << "</code></pre></div>\n"
        end
      end

      #: (Array[String], Integer, String) -> Integer
      def code_block(lines, i, out)
        body = [""]
        body.pop
        n = lines.size
        while i < n
          l = lines[i]
          if blank?(l)
            body << ""
          elsif indent(l) >= 4
            body << dedent(l, 4)
          else
            break
          end
          i += 1
        end
        body.pop while !body.empty? && body.last.to_s.empty?
        code_html(body.join("\n") + "\n", "", out)
        i
      end

      #: (Array[String], Integer, Integer, Integer, String, String) -> Integer
      def fenced_block(lines, i, ind, fl, s, out)
        c = s.getbyte(0)
        info = s.byteslice(fl, s.bytesize - fl).to_s.strip
        sp = info.index(" ")
        lang = sp.nil? ? info : info[0, sp].to_s
        body = [""]
        body.pop
        i += 1
        n = lines.size
        while i < n
          l = lines[i]
          li = indent(l)
          t = l.byteslice(li, l.bytesize - li).to_s.rstrip
          if li < 4 && t.bytesize >= fl && t.getbyte(0) == c
            k = 0
            k += 1 while k < t.bytesize && t.getbyte(k) == c
            if k == t.bytesize
              i += 1
              break
            end
          end
          body << dedent(l, ind)
          i += 1
        end
        code = body.join("\n")
        code << "\n" unless body.empty?
        code_html(code, lang, out)
        i
      end

      #: (Array[String], Integer, String) -> Integer
      def block_quote(lines, i, out)
        inner = [""]
        inner.pop
        n = lines.size
        while i < n
          l = lines[i]
          break if blank?(l)
          s = l.lstrip
          if s.start_with?(">")
            s = s.byteslice(1, s.bytesize - 1).to_s
            s = s.byteslice(1, s.bytesize - 1).to_s if s.start_with?(" ")
            inner << s
          elsif !inner.empty? && !block_start?(l)
            inner << l # a lazy continuation of the quote's paragraph
          else
            break
          end
          i += 1
        end
        out << "<blockquote>\n"
        blocks(inner, out, false)
        out << "</blockquote>\n"
        i
      end

      # Blank lines inside an item that separate its blocks (not those in a
      # fenced code block): such an item makes its list loose.
      #: (Array[String]) -> bool
      def inner_blank?(item)
        fence = 0
        seen_blank = false
        item.each do |l|
          s = l.lstrip
          if fence > 0
            fence = 0 if fence_length(s) >= fence && s.strip.bytesize == fence_length(s)
            next
          end
          fl = fence_length(s)
          if fl > 0
            return true if seen_blank
            fence = fl
            next
          end
          if blank?(l)
            seen_blank = true
          elsif seen_blank
            return true
          end
        end
        false
      end

      #: (Array[String], Integer, Array[Integer], String) -> Integer
      def list(lines, i, first, out)
        ordered = first[2] == 1
        start = first[3]
        items = [[""]]
        items.pop
        loose = false
        n = lines.size
        m = first
        while i < n && !m.empty? && (m[2] == 1) == ordered
          ind = m[0]
          content = ind + m[1]
          l = lines[i]
          item = [""]
          item.pop
          item << l.byteslice(content, l.bytesize - content).to_s # the first line, after its marker
          i += 1
          blank_run = 0
          while i < n
            l = lines[i]
            if blank?(l)
              blank_run += 1
              item << ""
              i += 1
              next
            end
            li = indent(l)
            if li >= content
              item << dedent(l, content)
              blank_run = 0
              i += 1
              next
            end
            break unless list_marker(l).empty? # the next item (or a list around this one)
            if blank_run == 0 && !block_start?(l) && !table_start?(lines, i)
              item << l.lstrip # lazy continuation
              i += 1
              next
            end
            break
          end
          # trailing blank lines belong between items (or after the list)
          trailing = 0
          while item.size > 1 && blank?(item.last.to_s)
            item.pop
            trailing += 1
          end
          loose = true if inner_blank?(item)
          items << item
          m = i < n ? list_marker(lines[i]) : m.first(0)
          if trailing > 0
            if !m.empty? && (m[2] == 1) == ordered && m[0] <= ind + 3
              loose = true
            else
              break # (the blank lines after the list are skipped by blocks)
            end
          end
          break if !m.empty? && m[0] > ind + 3
        end
        if ordered
          out << (start == 1 ? "<ol>\n" : "<ol start=\"" + start.to_s + "\">\n")
        else
          out << "<ul>\n"
        end
        items.each do |item|
          out << "<li>"
          body = +""
          blocks(item, body, !loose)
          out << body.chomp
          out << "</li>\n"
        end
        out << (ordered ? "</ol>\n" : "</ul>\n")
        i
      end

      #: (Array[String], Integer, String) -> Integer
      def table(lines, i, out)
        head = table_cells(lines[i])
        aligns = table_alignments(lines[i + 1])
        i += 2
        out << "<div class=\"table-wrap\"><table>\n<thead>\n<tr>"
        head.each_with_index { |c, k| out << cell("th", aligns[k].to_s, c) }
        out << "</tr>\n</thead>\n"
        body = false
        n = lines.size
        while i < n
          l = lines[i]
          break if blank?(l) || block_start?(l)
          unless body
            out << "<tbody>\n"
            body = true
          end
          cells = table_cells(l)
          out << "<tr>"
          k = 0
          while k < head.size
            out << cell("td", aligns[k].to_s, k < cells.size ? cells[k] : "")
            k += 1
          end
          out << "</tr>\n"
          i += 1
        end
        out << "</tbody>\n" if body
        out << "</table></div>\n"
        i
      end

      #: (String, String, String) -> String
      def cell(tag, align, text)
        a = align.empty? ? "" : " align=\"" + align + "\"" # (an attribute, not a style: works under a strict CSP)
        "<" + tag + a + ">" + inline(text) + "</" + tag + ">"
      end

      # ---- inline ----------------------------------------------------------------

      #: (Integer) -> bool
      def punct?(b)
        (b >= 33 && b <= 47) || (b >= 58 && b <= 64) || (b >= 91 && b <= 96) || (b >= 123 && b <= 126)
      end

      #: (Integer) -> bool
      def space?(b)
        b == 32 || b == 10 || b == 9 || b < 0
      end

      #: (Integer) -> bool
      def alnum?(b)
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b >= 128
      end

      #: (String, Integer) -> Integer
      def byte_at(s, i)
        return -1 if i < 0 || i >= s.bytesize
        s.getbyte(i).to_i
      end

      # Index just past the code span whose opening run of backticks starts
      # at i, or -1 when the run is never closed.
      #: (String, Integer) -> Integer
      def code_span_end(s, i)
        n = s.bytesize
        k = 0
        k += 1 while i + k < n && s.getbyte(i + k) == 96
        j = i + k
        while j < n
          if s.getbyte(j) == 96
            r = 0
            r += 1 while j + r < n && s.getbyte(j + r) == 96
            return j + r if r == k
            j += r
          else
            j += 1
          end
        end
        -1
      end

      # The index of the bracket closing the one at i (nested pairs, code
      # spans and escapes skipped), or -1.
      #: (String, Integer, Integer, Integer) -> Integer
      def closing(s, i, open, close)
        n = s.bytesize
        depth = 0
        j = i
        while j < n
          b = s.getbyte(j)
          if b == 92
            j += 2
            next
          end
          if b == 96 && open == 91
            e = code_span_end(s, j)
            if e > 0
              j = e
              next
            end
          end
          if b == open
            depth += 1
          elsif b == close
            depth -= 1
            return j if depth == 0
          end
          j += 1
        end
        -1
      end

      # The closing delimiter run for an opening run of `count` c's at i, or -1.
      #: (String, Integer, Integer, Integer) -> Integer
      def emphasis_closer(s, i, c, count)
        n = s.bytesize
        j = i + count
        while j < n
          b = s.getbyte(j)
          if b == 92
            j += 2
            next
          end
          if b == 96
            e = code_span_end(s, j)
            if e > 0
              j = e
              next
            end
          end
          if b == 91
            e = closing(s, j, 91, 93)
            if e > 0 && byte_at(s, e + 1) == 40
              e2 = closing(s, e + 1, 40, 41)
              if e2 > 0
                j = e2 + 1
                next
              end
            end
          end
          if b == c
            r = 0
            r += 1 while j + r < n && s.getbyte(j + r) == c
            if r == count && !space?(byte_at(s, j - 1)) && j > i + count
              return j unless c == 95 && alnum?(byte_at(s, j + r))
            end
            j += r
            next
          end
          j += 1
        end
        -1
      end

      # A link target made safe: "" when its scheme is not allowed;
      # relative targets mapped through links: / base_url:.
      #: (String) -> String
      def resolve(raw)
        url = raw.strip
        url = url.byteslice(1, url.bytesize - 2).to_s if url.start_with?("<") && url.end_with?(">")
        return url if url.start_with?("#")
        colon = url.index(":")
        if colon
          slash = url.index("/")
          q = url.index("?")
          h = url.index("#")
          scheme_end = colon
          if (slash.nil? || colon < slash) && (q.nil? || colon < q) && (h.nil? || colon < h)
            scheme = url[0, scheme_end].to_s.downcase
            return url if scheme == "http" || scheme == "https" || scheme == "mailto"
            return ""
          end
        end
        return url if url.start_with?("/")
        frag = ""
        base = url
        hi = url.index("#")
        if hi
          frag = url[hi, url.length - hi].to_s
          base = url[0, hi].to_s
        end
        mapped = @links[base]
        return mapped + frag unless mapped.nil?
        return url if @base_url.empty? || base.empty?
        Markdown.join_url(@base_url, base) + frag
      end

      #: (String) -> String
      def inline(s)
        out = +""
        n = s.bytesize
        i = 0
        start = 0
        while i < n
          b = s.getbyte(i)
          if b == 92 # backslash
            nb = byte_at(s, i + 1)
            if nb == 10
              out << Markdown.escape(s.byteslice(start, i - start).to_s) << "<br>\n"
              i += 2
              start = i
              next
            end
            if nb >= 0 && punct?(nb)
              out << Markdown.escape(s.byteslice(start, i - start).to_s) << Markdown.escape(nb.chr)
              i += 2
              start = i
              next
            end
            i += 1
            next
          end
          if b == 96 # `code`
            e = code_span_end(s, i)
            if e < 0
              k = 0
              k += 1 while i + k < n && s.getbyte(i + k) == 96
              i += k
              next
            end
            k = 0
            k += 1 while s.getbyte(i + k) == 96
            code = s.byteslice(i + k, e - k - i - k).to_s.gsub("\n", " ")
            if code.bytesize >= 2 && code.start_with?(" ") && code.end_with?(" ") && !code.strip.empty?
              code = code.byteslice(1, code.bytesize - 2).to_s
            end
            out << Markdown.escape(s.byteslice(start, i - start).to_s) << "<code>" << Markdown.escape(code) << "</code>"
            i = e
            start = i
            next
          end
          if b == 91 || (b == 33 && byte_at(s, i + 1) == 91) # [link](url) / ![image](src)
            image = b == 33
            o = image ? i + 1 : i
            e = closing(s, o, 91, 93)
            if e > 0 && byte_at(s, e + 1) == 40
              e2 = closing(s, e + 1, 40, 41)
              if e2 > 0
                label = s.byteslice(o + 1, e - o - 1).to_s
                dest = s.byteslice(e + 2, e2 - e - 2).to_s.strip
                title = ""
                sp = dest.index(" ")
                if sp && (dest.end_with?("\"") || dest.end_with?("'"))
                  title = dest[sp + 1, dest.length - sp - 1].to_s.strip
                  title = title[1, title.length - 2].to_s if title.length >= 2
                  dest = dest[0, sp].to_s
                end
                href = resolve(dest)
                out << Markdown.escape(s.byteslice(start, i - start).to_s)
                if image
                  if href.empty?
                    out << Markdown.escape(label)
                  else
                    out << "<img src=\"" << Markdown.escape(href) << "\" alt=\"" << Markdown.escape(label) << "\""
                    out << " title=\"" << Markdown.escape(title) << "\"" unless title.empty?
                    out << ">"
                  end
                elsif href.empty?
                  out << inline(label)
                else
                  out << "<a href=\"" << Markdown.escape(href) << "\""
                  out << " title=\"" << Markdown.escape(title) << "\"" unless title.empty?
                  out << ">" << inline(label) << "</a>"
                end
                i = e2 + 1
                start = i
                next
              end
            end
            i += 1
            next
          end
          if b == 60 # <https://autolink>
            e = i + 1
            e += 1 while e < n && s.getbyte(e) != 62 && s.getbyte(e) != 32 && s.getbyte(e) != 60
            if e < n && s.getbyte(e) == 62
              inner = s.byteslice(i + 1, e - i - 1).to_s
              if inner.start_with?("http://") || inner.start_with?("https://") || inner.start_with?("mailto:")
                out << Markdown.escape(s.byteslice(start, i - start).to_s)
                out << "<a href=\"" << Markdown.escape(inner) << "\">" << Markdown.escape(inner.delete_prefix("mailto:")) << "</a>"
                i = e + 1
                start = i
                next
              end
            end
            i += 1
            next
          end
          if b == 104 && (s.byteslice(i, 7) == "http://" || s.byteslice(i, 8) == "https://") && !alnum?(byte_at(s, i - 1))
            e = i
            e += 1 while e < n && !space?(s.getbyte(e)) && s.getbyte(e) != 60
            # trailing punctuation and unbalanced ) are not part of the URL
            while e > i
              t = s.getbyte(e - 1)
              if t == 46 || t == 44 || t == 59 || t == 58 || t == 33 || t == 63 || t == 39 || t == 34 || t == 42 || t == 95
                e -= 1
              elsif t == 41 && s.byteslice(i, e - i).to_s.count("(") < s.byteslice(i, e - i).to_s.count(")")
                e -= 1
              else
                break
              end
            end
            url = s.byteslice(i, e - i).to_s
            if url.bytesize > 8
              out << Markdown.escape(s.byteslice(start, i - start).to_s)
              out << "<a href=\"" << Markdown.escape(url) << "\">" << Markdown.escape(url) << "</a>"
              i = e
              start = i
              next
            end
            i += 1
            next
          end
          if b == 42 || b == 95 || b == 126 # *em* **strong** _em_ ~~del~~
            r = 0
            r += 1 while i + r < n && s.getbyte(i + r) == b
            ok = r <= 3 && !space?(byte_at(s, i + r))
            ok = false if b == 95 && alnum?(byte_at(s, i - 1))
            ok = false if b == 126 && r != 2
            if ok
              e = emphasis_closer(s, i, b, r)
              if e > 0
                inner = inline(s.byteslice(i + r, e - i - r).to_s)
                out << Markdown.escape(s.byteslice(start, i - start).to_s)
                if b == 126
                  out << "<del>" << inner << "</del>"
                elsif r == 1
                  out << "<em>" << inner << "</em>"
                elsif r == 2
                  out << "<strong>" << inner << "</strong>"
                else
                  out << "<strong><em>" << inner << "</em></strong>"
                end
                i = e + r
                start = i
                next
              end
            end
            i += r
            next
          end
          if b == 10 && i >= 2 && s.getbyte(i - 1) == 32 && s.getbyte(i - 2) == 32 # hard break
            out << Markdown.escape(s.byteslice(start, i - start).to_s.rstrip) << "<br>\n"
            i += 1
            start = i
            next
          end
          i += 1
        end
        out << Markdown.escape(s.byteslice(start, n - start).to_s) if start < n
        out
      end
    end

    # base_url + a relative path, with "./" and "../" segments collapsed.
    #: (String, String) -> String
    def self.join_url(base, rel)
      b = base
      cut = b.rindex("/")
      b = b[0, cut + 1].to_s if cut
      prefix = ""
      path = b + rel
      se = path.index("://")
      if se
        hs = path.index("/", se + 3)
        if hs.nil?
          return path
        end
        prefix = path[0, hs].to_s
        path = path[hs, path.length - hs].to_s
      end
      parts = [""]
      parts.pop
      path.split("/").each do |seg|
        if seg == ".."
          parts.pop if parts.size > 1
        elsif seg != "."
          parts << seg
        end
      end
      joined = parts.join("/")
      joined += "/" if path.end_with?("/") && !joined.end_with?("/")
      prefix + joined
    end
  end

  class Controller
    # <%= markdown(text) %>: the text rendered by Rusp::Markdown (safe HTML).
    def markdown(source)
      Rusp.raw(Markdown.render(source.to_s))
    end
  end
end
