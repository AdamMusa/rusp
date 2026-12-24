# Inflection, I18n interpolation and form-builder pieces that run on every
# form render, checked against the regexp versions they replaced.
class ViewSupportTest < Facet::TestCase
  def regexp_underscore(s)
    s.gsub(/([a-z\d])([A-Z])/, "\\1_\\2").gsub("::", "/").downcase
  end

  def regexp_interpolate(str, opts)
    return str unless str.include?("%{")
    str.gsub(/%\{(\w+)\}/) do |m|
      name = $1.to_s
      v = nil
      opts.each { |k, x| v = x if k.to_s == name }
      v.nil? ? m : v.to_s
    end
  end

  def test_underscore_matches_the_regexp
    ["Note", "BlogPost", "Admin::BlogPost", "HTMLParser", "Html5Video", "a1B", "aBcD", "ABC", "x", "",
     "Api::V2::UserSession", "Foo::Bar::Baz", "already_snake", "Ünïcode::Café", "Foo:Bar", "A::::B", "::Top"].each do |s|
      assert_equal regexp_underscore(s), Facet::Record.underscore(s), s
    end
    chars = "aZ09_:Bx"
    srand(3)
    500.times do
      s = +""
      rand(12).times { s << chars[rand(chars.size)].to_s }
      assert_equal regexp_underscore(s), Facet::Record.underscore(s), s
    end
  end

  def test_humanize_and_its_cache
    assert_equal "Author", Facet::Record.humanize("author_id")
    assert_equal "First name", Facet::Record.humanize("first_name")
    h = Facet::Record.humanize("first_name")
    h << " changed"
    assert_equal "First name", Facet::Record.humanize("first_name") # the cache hands out copies
    assert_equal "", Facet::Record.humanize("")
  end

  def test_interpolation_matches_the_regexp
    opts = { name: "Ann", count: 3, model: "Note", "x_1": "y" }
    ["Hello %{name}", "%{count} items", "%{missing} stays", "%{name}%{name}", "%{%{name}", "%{ name}", "%{}",
     "50%{", "%{name", "no placeholders", "", "%%{name}", "Create %{model}", "%{x_1}!", "café %{name} été",
     "%{näme}", "%{name}}"].each do |s|
      assert_equal regexp_interpolate(s, opts), Facet::I18n.interpolate(s, opts), s
    end
    assert_equal "Create Note", Facet::I18n.t("helpers.submit.create", model: "Note")
  end

  def test_form_builder_ids_and_attributes
    f = Facet::FormBuilder.new(nil, nil, "note")
    assert_equal "note_title", f.field_id(:title)
    assert_equal "note[title]", f.field_name(:title)
    assert_equal "<label for=\"note_title\">Title</label>", f.label(:title).to_s
    assert_equal "<label for=\"note_title\" class=\"big\">Name</label>", f.label(:title, "Name", class: "big").to_s
    assert_equal "<textarea id=\"note_body\" name=\"note[body]\" rows=\"6\"></textarea>", f.text_area(:body).to_s
    assert_equal "<textarea id=\"note_body\" name=\"note[body]\" rows=\"3\" data-x=\"1\"></textarea>",
                 f.text_area(:body, rows: 3, data: { x: 1 }).to_s
    nested = Facet::FormBuilder.new(nil, nil, "post[comments][0]")
    assert_equal "post_comments_0_body", nested.field_id(:body)
    assert_equal "post[comments][0][body]", nested.field_name(:body)
    top = Facet::FormBuilder.new(nil, nil, "")
    assert_equal "q", top.field_id(:q)
    assert_equal "<button type=\"submit\">Save</button>", top.submit("Save").to_s
  end

  def test_escape_html_keeps_its_contract
    clean = "plain text \u00e9"
    assert clean.equal?(Facet.escape_html(clean)), "nothing to escape: the String itself"
    assert_equal "a &amp; b &lt;i&gt; &quot;q&quot; &#39;s&#39;", Facet.escape_html("a & b <i> \"q\" 's'")
    assert_equal "caf\u00e9 &lt;3", Facet.escape_html("caf\u00e9 <3")
    assert_equal Encoding::UTF_8, Facet.escape_html("<\u00e9>").encoding
    long = ("x" * 100) + "&" + ("y" * 100)
    assert_equal ("x" * 100) + "&amp;" + ("y" * 100), Facet.escape_html(long)
    assert_equal "", Facet.escape_html("")
  end

  def test_cookie_escape_matches_the_regexp
    (0..255).each do |b| # the fast path answers what the gsub always did
      v = "a" + b.chr.force_encoding(Encoding::BINARY) + "z"
      assert_equal Facet::Cookies.escape_bytes(v), Facet::Cookies.escape(v), "byte #{b}"
    end
    session = "n4PEllFdWCqiY4ei2l06Lh62FahgFLPrWhjV-lMthxKm.48nqpjq-zdCK7kmh.-tSpf8fP2dL6vttsb2f08g"
    assert session.equal?(Facet::Cookies.escape(session))
    assert_equal "caf%C3%A9%20au%20lait%3B%25", Facet::Cookies.escape("caf\u00e9 au lait;%")
    assert_equal Facet::Cookies.escape_bytes("a#b$c&d"), Facet::Cookies.escape("a#b$c&d")
  end
end
