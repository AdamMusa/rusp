# Inflection, I18n interpolation and form-builder pieces that run on every
# form render, checked against the regexp versions they replaced.
class ViewSupportTest < Rusp::TestCase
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
      assert_equal regexp_underscore(s), Rusp::Record.underscore(s), s
    end
    chars = "aZ09_:Bx"
    srand(3)
    500.times do
      s = +""
      rand(12).times { s << chars[rand(chars.size)].to_s }
      assert_equal regexp_underscore(s), Rusp::Record.underscore(s), s
    end
  end

  def test_humanize_and_its_cache
    assert_equal "Author", Rusp::Record.humanize("author_id")
    assert_equal "First name", Rusp::Record.humanize("first_name")
    h = Rusp::Record.humanize("first_name")
    h << " changed"
    assert_equal "First name", Rusp::Record.humanize("first_name") # the cache hands out copies
    assert_equal "", Rusp::Record.humanize("")
  end

  def test_interpolation_matches_the_regexp
    opts = { name: "Ann", count: 3, model: "Note", "x_1": "y" }
    ["Hello %{name}", "%{count} items", "%{missing} stays", "%{name}%{name}", "%{%{name}", "%{ name}", "%{}",
     "50%{", "%{name", "no placeholders", "", "%%{name}", "Create %{model}", "%{x_1}!", "café %{name} été",
     "%{näme}", "%{name}}"].each do |s|
      assert_equal regexp_interpolate(s, opts), Rusp::I18n.interpolate(s, opts), s
    end
    assert_equal "Create Note", Rusp::I18n.t("helpers.submit.create", model: "Note")
  end

  def test_form_builder_ids_and_attributes
    f = Rusp::FormBuilder.new(nil, nil, "note")
    assert_equal "note_title", f.field_id(:title)
    assert_equal "note[title]", f.field_name(:title)
    assert_equal "<label for=\"note_title\">Title</label>", f.label(:title).to_s
    assert_equal "<label for=\"note_title\" class=\"big\">Name</label>", f.label(:title, "Name", class: "big").to_s
    assert_equal "<textarea id=\"note_body\" name=\"note[body]\" rows=\"6\"></textarea>", f.text_area(:body).to_s
    assert_equal "<textarea id=\"note_body\" name=\"note[body]\" rows=\"3\" data-x=\"1\"></textarea>",
                 f.text_area(:body, rows: 3, data: { x: 1 }).to_s
    nested = Rusp::FormBuilder.new(nil, nil, "post[comments][0]")
    assert_equal "post_comments_0_body", nested.field_id(:body)
    assert_equal "post[comments][0][body]", nested.field_name(:body)
    top = Rusp::FormBuilder.new(nil, nil, "")
    assert_equal "q", top.field_id(:q)
    assert_equal "<input type=\"submit\" name=\"commit\" value=\"Save\">", top.submit("Save").to_s
    assert_equal "<input type=\"submit\" value=\"Go &amp; see\" class=\"btn\">", top.submit("Go & see", name: nil, class: "btn").to_s
  end

  def test_escape_html_keeps_its_contract
    clean = "plain text \u00e9"
    assert clean.equal?(Rusp.escape_html(clean)), "nothing to escape: the String itself"
    assert_equal "a &amp; b &lt;i&gt; &quot;q&quot; &#39;s&#39;", Rusp.escape_html("a & b <i> \"q\" 's'")
    assert_equal "caf\u00e9 &lt;3", Rusp.escape_html("caf\u00e9 <3")
    assert_equal Encoding::UTF_8, Rusp.escape_html("<\u00e9>").encoding
    long = ("x" * 100) + "&" + ("y" * 100)
    assert_equal ("x" * 100) + "&amp;" + ("y" * 100), Rusp.escape_html(long)
    many = "<a href=\"x\">'&'</a> " * 500 # grown once, to the counted size
    assert_equal "&lt;a href=&quot;x&quot;&gt;&#39;&amp;&#39;&lt;/a&gt; " * 500, Rusp.escape_html(many)
    assert_equal "", Rusp.escape_html("")
  end

  def test_cookie_escape_matches_the_regexp
    (0..255).each do |b| # the fast path answers what the gsub always did
      v = "a" + b.chr.force_encoding(Encoding::BINARY) + "z"
      assert_equal Rusp::Cookies.escape_bytes(v), Rusp::Cookies.escape(v), "byte #{b}"
    end
    session = "n4PEllFdWCqiY4ei2l06Lh62FahgFLPrWhjV-lMthxKm.48nqpjq-zdCK7kmh.-tSpf8fP2dL6vttsb2f08g"
    assert session.equal?(Rusp::Cookies.escape(session))
    assert_equal "caf%C3%A9%20au%20lait%3B%25", Rusp::Cookies.escape("caf\u00e9 au lait;%")
    assert_equal Rusp::Cookies.escape_bytes("a#b$c&d"), Rusp::Cookies.escape("a#b$c&d")
  end

  # A value with # $ & (and the other characters a cookie cannot carry
  # bare) comes back from the request's Cookie header as it was set; # $ &
  # are percent-encoded on the way out.
  def test_cookie_value_with_hash_dollar_ampersand_round_trips
    ["a#b$c&d", "#$&", "x=1&y=2#frag", "caf\u00e9 $5 & up; \"q\" #1", "100%"].each do |v|
      enc = Rusp::Cookies.escape(v)
      refute_match(/[\#$&;" ]/, enc, v)
      assert_equal v, Rusp::Params.unescape(enc), v
    end
    assert_equal "a%23b%24c%26d", Rusp::Cookies.escape("a#b$c&d")
  end

  def regexp_datetime(s, need_seconds)
    m = need_seconds ? s.match(/(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d):(\d\d)/) : s.match(/(\d{4})-(\d\d)-(\d\d)(?:[ T](\d\d):(\d\d)(?::(\d\d))?)?/)
    return nil unless m
    [m[1].to_i, m[2].to_i, m[3].to_i, m[4].to_i, m[5].to_i, m[6].to_i]
  end

  def regexp_strftime(tm, fmt, loc)
    fmt.gsub(/%[-_0^#]?[a-zA-Z%]/) do |d|
      c = d[d.length - 1].to_s
      if c == "B" then Rusp::I18n.lookup(loc, "date.month_names.#{tm.month}") || tm.strftime(d)
      elsif c == "b" then Rusp::I18n.lookup(loc, "date.abbr_month_names.#{tm.month}") || tm.strftime(d)
      elsif c == "A" then Rusp::I18n.lookup(loc, "date.day_names.#{tm.wday}") || tm.strftime(d)
      elsif c == "a" then Rusp::I18n.lookup(loc, "date.abbr_day_names.#{tm.wday}") || tm.strftime(d)
      elsif c == "p" then Rusp::I18n.lookup(loc, tm.hour < 12 ? "time.am" : "time.pm") || tm.strftime(d)
      else tm.strftime(d)
      end
    end
  end

  def test_date_scans_match_the_regexps
    ["2026-12-22", "2026-12-22 10:05:00", "2026-12-22T10:05", "x2026-12-22 10:05:07y", "12026-1-22", "2026-12-2",
     "2026-12-22 10:5", "2026-12-22 10:05:0", "on 2026-12-22T23:59:58Z", "", "10:05", "1:2", "a:b", "2026-12-22  10:05:00",
     "99999-12-22 10:05:00", "2026-12-221 10:05"].each do |s|
      assert_equal regexp_datetime(s, false), Rusp.scan_datetime(s, false), s
      assert_equal regexp_datetime(s, true), Rusp.scan_datetime(s, true), s
      assert_equal s.match?(/\d:\d/), Rusp.digit_colon_digit?(s), s
    end
    chars = "0123456789-: Tx"
    srand(11)
    3000.times do
      s = +""
      rand(24).times { s << chars[rand(chars.size)].to_s }
      assert_equal regexp_datetime(s, false), Rusp.scan_datetime(s, false), s
      assert_equal regexp_datetime(s, true), Rusp.scan_datetime(s, true), s
      assert_equal s.match?(/\d:\d/), Rusp.digit_colon_digit?(s), s
    end
    assert_equal Time.utc(2026, 12, 22, 10, 5, 0), Rusp.to_time("2026-12-22 10:05:00")
    assert_nil Rusp.to_time("no date")
  end

  def test_localized_strftime_matches_the_regexp
    tm = Time.utc(2026, 12, 22, 15, 4, 5)
    ["%Y-%m-%d", "%B %-d, %Y", "%a, %d %b %Y %H:%M:%S %z", "%A %-d %B", "%I:%M %p", "100%", "%%", "%-", "%_d", "%^a",
     "%#b", "% d", "%", "plain", "", "caf\u00e9 %B", "%0d %-H"].each do |f|
      assert_equal regexp_strftime(tm, f, "en"), Rusp::I18n.strftime(tm, f, "en"), f
    end
    chars = "%-_0^#aAbBpdYmHMSz x"
    srand(5)
    1000.times do
      f = +""
      rand(10).times { f << chars[rand(chars.size)].to_s }
      assert_equal regexp_strftime(tm, f, "en"), Rusp::I18n.strftime(tm, f, "en"), f
    end
    assert_equal "December 22, 2026", Rusp::I18n.l("2026-12-22", format: :long)
  end
end
