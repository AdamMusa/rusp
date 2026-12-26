# Rusp::Markdown (lib/rusp/view/markdown.rb): each block and inline
# construct, link rewriting, heading ids, and that nothing in the source
# reaches the page unescaped.
class MarkdownTest < Rusp::TestCase
  def md(s)
    Rusp::Markdown.render(s)
  end

  def test_headings_paragraphs_and_ids
    assert_equal "<h1 id=\"hello-world\">Hello world</h1>\n<p>Some text\non two lines.</p>\n",
                 md("# Hello world\n\nSome text\non two lines.\n")
    assert_equal "<h3 id=\"closed\">Closed</h3>\n", md("### Closed ###")
    assert_equal "<p>#nospace</p>\n", md("#nospace")
    doc = Rusp::Markdown::Document.new("# Title\n## Live components (`Rusp::Live`)\n## Same\n## Same\n")
    assert_equal "Title", doc.title
    assert_equal ["title", "live-components-rusplive", "same", "same-1"], doc.headings.map(&:anchor)
    assert_equal [1, 2, 2, 2], doc.headings.map(&:level)
    assert_equal "Live components (Rusp::Live)", doc.headings[1].text
  end

  def test_anchor_links
    doc = Rusp::Markdown::Document.new("## Setup", anchors: true)
    assert_includes doc.html, "<h2 id=\"setup\">Setup <a class=\"heading-anchor\" href=\"#setup\""
  end

  def test_emphasis_strong_code_and_escapes
    assert_equal "<p><em>a</em> <strong>b</strong> <strong><em>c</em></strong> <del>d</del></p>\n", md("*a* **b** ***c*** ~~d~~")
    assert_equal "<p>snake_case_name and <em>em</em></p>\n", md("snake_case_name and _em_")
    assert_equal "<p><code>a &lt; b</code> and <code>x`y</code></p>\n", md("`a < b` and `` x`y ``")
    assert_equal "<p>*not em* and 2 * 3 * 4</p>\n", md("\\*not em\\* and 2 * 3 * 4")
    assert_equal "<p><strong>bold with <code>code</code> inside</strong></p>\n", md("**bold with `code` inside**")
    assert_equal "<p>line<br>\nbreak</p>\n", md("line  \nbreak")
  end

  def test_links_images_and_autolinks
    assert_equal "<p><a href=\"https://example.com/a?b=1&amp;c=2\">x <em>y</em></a></p>\n",
                 md("[x *y*](https://example.com/a?b=1&c=2)")
    assert_equal "<p><a href=\"/p\" title=\"T\">t</a></p>\n", md("[t](/p \"T\")")
    assert_equal "<p><img src=\"/i.png\" alt=\"pic\"></p>\n", md("![pic](/i.png)")
    assert_equal "<p>see <a href=\"https://rusp.example/x\">https://rusp.example/x</a>.</p>\n", md("see https://rusp.example/x.")
    assert_equal "<p><a href=\"https://a.b\">https://a.b</a></p>\n", md("<https://a.b>")
  end

  def test_unsafe_urls_lose_their_link
    assert_equal "<p>click</p>\n", md("[click](javascript:alert(1))")
    assert_equal "<p>x</p>\n", md("[x](JAVASCRIPT:alert(1))")
    assert_equal "<p>img</p>\n", md("![img](data:text/html;base64,PHNjcmlwdD4=)")
    assert_equal "<p><a href=\"mailto:a@b.co\">mail</a></p>\n", md("[mail](mailto:a@b.co)")
  end

  def test_raw_html_is_escaped
    assert_equal "<p>&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;</p>\n", md("<script>alert(\"x\")</script>")
    assert_equal "<p>&lt;img src=x onerror=alert(1)&gt;</p>\n", md("<img src=x onerror=alert(1)>")
    assert_equal "<p><a href=\"/a&quot;onmouseover=&quot;x\">t</a></p>\n", md("[t](/a\"onmouseover=\"x)")
    html = md("```html\"><script>\n<b>\n```")
    refute_includes html, "<script>"
    refute_includes html, "<b>"
  end

  def test_unknown_languages_are_labelled_not_highlighted
    assert_equal "<div class=\"code-block\" data-lang=\"ini\"><div class=\"code-lang\">ini</div><pre><code class=\"language-ini\">" \
                 "a = &lt;b&gt;\n</code></pre></div>\n", md("```ini\na = <b>\n```")
  end

  def test_fenced_and_indented_code
    assert_equal "<div class=\"code-block\" data-lang=\"ruby\"><div class=\"code-lang\">ruby</div><pre><code class=\"language-ruby\">" \
                 "puts <span class=\"tok-str\">&quot;hi&quot;</span> <span class=\"tok-com\"># not a heading</span>\n\n" \
                 "  x <span class=\"tok-op\">=</span> <span class=\"tok-num\">1</span>\n</code></pre></div>\n",
                 md("```ruby\nputs \"hi\" # not a heading\n\n  x = 1\n```\n")
    assert_equal "<pre><code>plain\n</code></pre>\n", md("~~~\nplain\n~~~")
    assert_equal "<pre><code>indented\n  more\n</code></pre>\n", md("    indented\n      more\n")
  end

  def test_lists
    assert_equal "<ul>\n<li>a</li>\n<li>b\n<ul>\n<li>c</li>\n</ul></li>\n</ul>\n", md("- a\n- b\n  - c\n")
    assert_equal "<ol start=\"3\">\n<li>x</li>\n<li>y</li>\n</ol>\n", md("3. x\n4. y\n")
    assert_equal "<ul>\n<li><p>loose</p></li>\n<li><p>items</p></li>\n</ul>\n", md("* loose\n\n* items\n")
    html = md("1. step\n\n   ```sh\n   make\n   ```\n2. next\n")
    assert_includes html, "<li><p>step</p>\n<div class=\"code-block\" data-lang=\"sh\">"
    assert_includes html, "<span class=\"tok-fn\">make</span>\n</code></pre></div></li>"
  end

  def test_tables
    src = "| Name | Size |\n|:-----|-----:|\n| `a \\| b` | 1 |\n| c |\n"
    assert_equal "<div class=\"table-wrap\"><table>\n<thead>\n<tr><th align=\"left\">Name</th><th align=\"right\">Size</th></tr>\n" \
                 "</thead>\n<tbody>\n<tr><td align=\"left\"><code>a | b</code></td><td align=\"right\">1</td></tr>\n" \
                 "<tr><td align=\"left\">c</td><td align=\"right\"></td></tr>\n</tbody>\n</table></div>\n", md(src)
  end

  def test_block_quotes_and_rules
    assert_equal "<blockquote>\n<p>quoted <em>text</em>\ncontinues</p>\n</blockquote>\n<hr>\n", md("> quoted *text*\ncontinues\n\n---\n")
  end

  def test_link_rewriting
    doc = Rusp::Markdown::Document.new("[d](deploy.md#tls) [r](routing.md) [b](../bench/run.rb) [x](#here) [e](https://x.io)",
                                       links: { "deploy.md" => "/guides/deploy", "routing.md" => "/guides/routing" },
                                       base_url: "https://example.com/blob/master/docs/")
    assert_equal "<p><a href=\"/guides/deploy#tls\">d</a> <a href=\"/guides/routing\">r</a> " \
                 "<a href=\"https://example.com/blob/master/bench/run.rb\">b</a> <a href=\"#here\">x</a> " \
                 "<a href=\"https://x.io\">e</a></p>\n", doc.html
  end
end
