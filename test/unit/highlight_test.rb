# Rusp::Highlight (lib/rusp/view/highlight.rb): the tokens of each
# language, and -- for random and hostile input in every language -- that
# the output is the input, HTML-escaped, with nothing but token spans
# added.
class HighlightTest < Rusp::TestCase
  CLASSES = %w[tok-kw tok-str tok-com tok-num tok-sym tok-const tok-var tok-fn tok-op tok-tag tok-attr]
  LANGS = %w[ruby erb js ts sh sql yaml json html css]

  def hl(code, lang)
    Rusp::Highlight.html(code, lang)
  end

  # The input back from the output, or a description of what is wrong:
  # only <span class="tok-..."> and </span> tags, balanced, and only the
  # five entities the escaper writes.
  def reveal(html)
    out = +""
    depth = 0
    i = 0
    n = html.bytesize
    while i < n
      b = html.getbyte(i)
      if b == 60
        if html.byteslice(i, 7) == "</span>"
          return "unbalanced </span> at #{i}" if depth == 0
          depth -= 1
          i += 7
          next
        end
        return "a tag that is not a span at #{i}: #{html.byteslice(i, 30).inspect}" unless html.byteslice(i, 13) == "<span class=\""
        close = i + 13
        close += 1 while close < n && html.getbyte(close) != 34
        return "an unclosed span tag" unless close + 1 < n && html.getbyte(close + 1) == 62
        cls = html.byteslice(i + 13, close - i - 13).to_s
        return "an unknown class #{cls.inspect}" unless CLASSES.include?(cls)
        return "a nested span" if depth > 0
        depth += 1
        i = close + 2
        next
      end
      return "a raw > at #{i}" if b == 62
      return "a raw quote at #{i}" if b == 34 || b == 39
      if b == 38
        ent = ["&amp;", "&lt;", "&gt;", "&quot;", "&#39;"].find { |e| html.byteslice(i, e.bytesize) == e }
        return "a bare & at #{i}" if ent.nil?
        out << { "&amp;" => "&", "&lt;" => "<", "&gt;" => ">", "&quot;" => "\"", "&#39;" => "'" }[ent].to_s
        i += ent.bytesize
        next
      end
      out << html.byteslice(i, 1).to_s
      i += 1
    end
    return "#{depth} span(s) left open" if depth != 0
    out
  end

  def assert_faithful(code, lang)
    got = reveal(hl(code, lang))
    assert_equal code.b, got.b, "#{lang}: #{code.inspect}"
  end

  def test_ruby_tokens
    html = hl("class Post < ApplicationRecord # c\n  scope :published, -> { where(published: true) }\nend\n", "ruby")
    assert_includes html, "<span class=\"tok-kw\">class</span> <span class=\"tok-const\">Post</span>"
    assert_includes html, "<span class=\"tok-com\"># c</span>"
    assert_includes html, "<span class=\"tok-sym\">:published</span>"
    assert_includes html, "<span class=\"tok-sym\">published:</span> <span class=\"tok-kw\">true</span>"
    html = hl("x = \"a \#{n + 1} b\" + 'q'; @v = $stdin; @@c = 1_000.5; z = /ab+c/i; w = 3 / 2", "rb")
    assert_includes html, "<span class=\"tok-str\">&quot;a </span><span class=\"tok-op\">\#{</span>n <span class=\"tok-op\">+</span> <span class=\"tok-num\">1</span><span class=\"tok-op\">}</span>"
    assert_includes html, "<span class=\"tok-var\">@v</span>"
    assert_includes html, "<span class=\"tok-var\">@@c</span>"
    assert_includes html, "<span class=\"tok-num\">1_000.5</span>"
    assert_includes html, "<span class=\"tok-str\">/ab+c/i</span>"
    assert_includes html, "<span class=\"tok-num\">3</span> <span class=\"tok-op\">/</span> <span class=\"tok-num\">2</span>"
    html = hl("def self.cheap(limit = 10)\n  s = <<~SQL\n    SELECT 1\n  SQL\n  %w[a b]\nend", "ruby")
    assert_includes html, "<span class=\"tok-fn\">cheap</span>"
    assert_includes html, "<span class=\"tok-str\">&lt;&lt;~SQL</span>\n<span class=\"tok-str\">    SELECT 1\n  SQL\n</span>"
    assert_includes html, "<span class=\"tok-str\">%w[a b]</span>"
  end

  def test_erb_html_tokens
    html = hl("<p id=\"<%= dom_id(post) %>\"><%# note %><% if x %>hi &amp;<% end %></p>", "erb")
    assert_includes html, "<span class=\"tok-tag\">&lt;p</span> <span class=\"tok-attr\">id</span>="
    assert_includes html, "<span class=\"tok-tag\">&lt;%=</span> <span class=\"tok-fn\">dom_id</span>(post) <span class=\"tok-tag\">%&gt;</span>"
    assert_includes html, "<span class=\"tok-com\">&lt;%# note %&gt;</span>"
    assert_includes html, "<span class=\"tok-kw\">if</span>"
    assert_includes hl("<!-- c --><style>a { color: red }</style>", "html"), "<span class=\"tok-attr\">color</span>"
  end

  def test_other_languages
    assert_includes hl("const a = `x ${b}`; // c", "js"), "<span class=\"tok-op\">${</span>b<span class=\"tok-op\">}</span>"
    assert_includes hl("function go(x: number) { return 1 }", "ts"), "<span class=\"tok-fn\">go</span>"
    assert_includes hl("rusp new blog --api \"$HOME\" # c", "sh"), "<span class=\"tok-fn\">rusp</span> new blog <span class=\"tok-attr\">--api</span>"
    assert_includes hl("SELECT id FROM t WHERE x = 'a''b' -- c", "sql"), "<span class=\"tok-str\">&#39;a&#39;&#39;b&#39;</span>"
    assert_includes hl("pool: 5 # c\nhost: \"x\"", "yaml"), "<span class=\"tok-attr\">pool</span>: <span class=\"tok-num\">5</span> <span class=\"tok-com\"># c</span>"
    assert_includes hl("{\"a\": [1, true]}", "json"), "<span class=\"tok-attr\">&quot;a&quot;</span>: [<span class=\"tok-num\">1</span>, <span class=\"tok-kw\">true</span>]"
    assert_includes hl(".a { width: 10px !important; --x: 1 }", "css"), "<span class=\"tok-num\">10px</span> <span class=\"tok-kw\">!important</span>"
  end

  def test_unknown_languages_are_plain
    assert_equal "&lt;b&gt;x&lt;/b&gt; &amp; &quot;y&quot;", hl("<b>x</b> & \"y\"", "brainfuck")
    assert_equal "a", hl("a", "")
  end

  def test_hostile_input_is_never_markup
    hostile = ["<script>alert(1)</script>", "\"><img src=x onerror=alert(1)>", "<% %><%= \"</span><b>\" %>", "</span>",
               "<span class=\"tok-kw\">x</span>", "#{'#{'}\"<", "<<~X\n<b>\nX", "%w[<i>]", "/<a>/", "`${'<'}`", "&lt;", "&#x3c;",
               "<!-- <b> -->", "<style></style><b>", "<a href='javascript:x'>", " \u0000ÿ", "\xff\xfe<>".b.force_encoding("UTF-8")]
    LANGS.each do |lang|
      hostile.each { |h| assert_faithful(h, lang) }
    end
  end

  def test_random_input_is_reproduced_exactly
    alphabet = ["<", ">", "&", "\"", "'", "`", "#", "{", "}", "$", "%", "/", "*", "-", "\n", " ", ":", "@", "=", "\\",
                "a", "Z", "1", "x", "def ", "<%", "%>", "<!--", "-->", "<<~E\n", "E\n", "\#{", "${", "//", "/*", "*/", "--",
                "é", "\t", ";", "(", ")", "[", "]", ",", ".", "!", "?", "|", "~", "<span", "</span>"]
    srand(7)
    LANGS.each do |lang|
      200.times do
        s = +""
        rand(60).times { s << alphabet[rand(alphabet.size)].to_s }
        assert_faithful(s, lang)
      end
    end
  end

  # Four times the input takes about four times as long (a quadratic
  # scan would take sixteen): the best of three runs, every language.
  def test_long_input_stays_linear
    unit = "x = \"a \#{b}\" # c\n<p class=\"x\">'q' --c /* d */ ${e}\n" * 300 + ("\"" * 200) + ("\#{" * 200) + ("<%" * 100)
    LANGS.each do |lang|
      small = best_time(unit, lang)
      large = best_time(unit * 4, lang)
      assert large < small * 10 + 0.2, "#{lang}: #{small}s for #{unit.bytesize} bytes, #{large}s for 4x"
    end
  end

  def best_time(code, lang)
    best = 1000.0
    3.times do
      t0 = Time.now
      hl(code, lang)
      d = Time.now - t0
      best = d if d < best
    end
    best
  end
end
