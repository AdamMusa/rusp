# Security regressions at unit level (docs/security.md); the black-box
# ones are in test/security_feature_test.rb.
class SecurityTest < Rusp::TestCase
  # Every HTTP/1.1 request carries one Host field (a request without it
  # is a 400): added to each head that has none.
  def with_host(head)
    b = head.b
    return b if b.downcase.include?("\r\nhost:") || !b.include?(" HTTP/1.1\r\n".b)
    b.sub(" HTTP/1.1\r\n".b, " HTTP/1.1\r\nHost: t\r\n".b)
  end

  def parse_status(head)
    pr = Rusp::Parser.new(8192, 1024)
    r = pr.parse(with_host(head).b, 0)
    r.nil? ? pr.status : 200
  end

  # ---- HTTP head syntax (request smuggling) ---------------------------------

  def test_well_formed_heads_still_parse
    assert_equal 200, parse_status("GET / HTTP/1.1\r\nHost: a\r\nX-Tab: a\tb\r\nX-Utf8: \xC3\xA9\r\n\r\n")
    assert_equal 200, parse_status("GET / HTTP/1.0\r\n\r\n")
    assert_equal 200, parse_status("GET / HTTP/1.1\r\nEmpty:\r\n\r\n")
  end

  def test_bare_lf_inside_a_field_is_400
    # A proxy that ends lines at LF would see a Transfer-Encoding here.
    assert_equal 400, parse_status("POST / HTTP/1.1\r\nX: a\nTransfer-Encoding: chunked\r\nContent-Length: 3\r\n\r\nabc")
  end

  def test_bare_cr_is_400
    assert_equal 400, parse_status("GET / HTTP/1.1\r\nX: a\rb\r\n\r\n")
  end

  def test_obs_fold_is_400
    assert_equal 400, parse_status("GET / HTTP/1.1\r\nX: a\r\n Transfer-Encoding: chunked\r\n\r\n")
    assert_equal 400, parse_status("GET / HTTP/1.1\r\nX: a\r\n\tb\r\n\r\n")
  end

  def test_control_bytes_are_400
    assert_equal 400, parse_status("GET / HTTP/1.1\r\nX: a\u0000b\r\n\r\n")
    assert_equal 400, parse_status("GET / HTTP/1.1\r\nX: a\u007Fb\r\n\r\n")
    assert_equal 400, parse_status("GET /a\u0001b HTTP/1.1\r\n\r\n")
    assert_equal 400, parse_status("GET /a\tb HTTP/1.1\r\n\r\n")
  end

  def test_malformed_field_lines_are_400
    assert_equal 400, parse_status("GET / HTTP/1.1\r\nno colon here\r\n\r\n")
    assert_equal 400, parse_status("GET / HTTP/1.1\r\n: empty name\r\n\r\n")
    assert_equal 400, parse_status("GET / HTTP/1.1\r\nX Y: z\r\n\r\n")
    assert_equal 400, parse_status("GET / HTTP/1.1\r\nHost : a\r\n\r\n")
    assert_equal 400, parse_status("GET / HTTP/1.1\r\nX(y): z\r\n\r\n")
  end

  # Two Host fields: a proxy routes by the first, Request#host read the
  # last (an absolute URL the app built -- a reset link -- could name the
  # client's choice of host). RFC 9112 3.2: 400.
  def test_a_second_host_field_is_400
    assert_equal 400, parse_status("GET / HTTP/1.1\r\nHost: app.example\r\nhOsT: evil.example\r\n\r\n")
    assert_equal 200, parse_status("GET / HTTP/1.1\r\nHost: app.example\r\nX-Host: b\r\nHosts: c\r\n\r\n")
  end

  # The response field checks are one C pass each now: the same fields are
  # dropped (CR, LF and NUL anywhere, bad names), UTF-8 values are kept,
  # and a default security header set by the action replaces the default
  # whether the action sets one field or many.
  def test_response_field_checks
    assert Rusp::Response.value_ok?("caf\u00e9 \t ok")
    refute Rusp::Response.value_ok?("a\0b")
    refute Rusp::Response.value_ok?("a\rb")
    refute Rusp::Response.value_ok?("a\nb")
    assert Rusp::Response.value_ok?("")
    assert Rusp::Response.field_ok?("X-Ok", "v")
    refute Rusp::Response.field_ok?("", "v")
    refute Rusp::Response.field_ok?("X:Y", "v")
    refute Rusp::Response.field_ok?("X Y", "v")
    refute Rusp::Response.field_ok?("X\0Y", "v")
    refute Rusp::Response.field_ok?("X-Ok", "v\r\nX-Evil: 1")
    date = "Server: Rusp\r\nDate: Thu, 01 Jan 2026 00:00:00 GMT\r\n"
    one = Rusp::Response.new
    one.headers["X-Frame-Options"] = "DENY"
    out = +"".b
    one.write_to(out, date, true, false)
    assert_equal 1, out.scan("X-Frame-Options").size
    assert out.include?("X-Frame-Options: DENY\r\n")
    assert out.include?("Permissions-Policy: camera=()")
    many = Rusp::Response.new
    %w[A B C D E F G].each { |x| many.headers["X-" + x] = x }
    many.headers["Referrer-Policy"] = "no-referrer"
    out = +"".b
    many.write_to(out, date, true, false)
    assert_equal 1, out.scan("Referrer-Policy").size
    assert out.include?("Referrer-Policy: no-referrer\r\n")
    assert out.include?("X-Content-Type-Options: nosniff\r\n")
    assert out.include?("X-G: G\r\n")
  end

  def test_too_many_header_fields_is_431
    head = +"GET / HTTP/1.1\r\n"
    150.times { |i| head << "X-#{i}: v\r\n" }
    head << "\r\n"
    assert_equal 431, parse_status(head)
  end

  # ---- multipart: the client's Content-Type is served back later ------------

  def test_multipart_content_type_must_be_a_plain_media_type
    body = "--XB\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.png\"\r\n" \
           "Content-Type: image/png\nX-Injected: 1\r\n\r\nPNG\r\n--XB\r\n" \
           "Content-Disposition: form-data; name=\"g\"; filename=\"b.txt\"\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nhi\r\n--XB--\r\n"
    m = Rusp::Multipart.parse(body, "XB")
    assert_equal "application/octet-stream", m.files[0].content_type
    assert_equal "text/plain; charset=utf-8", m.files[1].content_type
  end

  def test_response_drops_header_fields_with_crlf
    r = Rusp::Response.new
    r.headers["Location"] = "/x\r\nSet-Cookie: a=1"
    r.headers["X-Ok"] = "fine"
    r.headers["X-Bad\r\nX-Evil"] = "1"
    r.add_cookie("a=1\r\nX-Evil: 2")
    out = +""
    r.write_to(out, "", true, false)
    refute out.include?("Set-Cookie: a=1")
    refute out.include?("X-Evil")
    assert out.include?("X-Ok: fine\r\n")
  end

  # ---- CORS -----------------------------------------------------------------

  def test_cors_wildcard_with_credentials_is_refused
    assert_raises(ArgumentError) { Rusp.cors(origins: "*", credentials: true) }
    assert_nil Rusp::APP.cors
  end

  # ---- client IP behind a proxy ----------------------------------------------

  def test_remote_ip_takes_the_entry_the_trusted_proxy_appended
    ENV["RUSP_TRUST_PROXY"] = "1"
    r = Rusp::Parser.new(8192, 1024).parse("GET / HTTP/1.1\r\nHost: t\r\nX-Forwarded-For: 6.6.6.6, 203.0.113.9\r\n\r\n".b, 0)
    # the client wrote "6.6.6.6"; the proxy appended the address it saw
    assert_equal "203.0.113.9", r.remote_ip
    ENV["RUSP_PROXY_HOPS"] = "2"
    assert_equal "6.6.6.6", r.remote_ip
    ENV.delete("RUSP_PROXY_HOPS")
    ENV.delete("RUSP_TRUST_PROXY")
  end

  # ---- JSON and params DoS ----------------------------------------------------

  def test_json_numbers_too_long_are_refused
    assert_raises(JSON::ParserError) { JSON.parse("[1" + "1" * 5000 + "]") }
    assert_raises(JSON::ParserError) { JSON.parse("[1." + "1" * 5000 + "]") }
    assert_equal 12_345_678_901_234_567_890_123, JSON.parse("[12345678901234567890123]")[0]
  end

  def test_untrusted_json_member_limits
    big = "{" + (0...1500).map { |i| "\"k#{i}\":1" }.join(",") + "}"
    assert_equal 1500, JSON.parse(big).size # trusted JSON: no limit
    assert_raises(JSON::ParserError) { JSON.parse_untrusted(big) }
    many = "[" + (0...12).map { "{" + (0...999).map { |i| "\"k#{i}\":1" }.join(",") + "}" }.join(",") + "]"
    assert_raises(JSON::ParserError) { JSON.parse_untrusted(many) }
    assert_equal 1, JSON.parse_untrusted("{\"a\":{\"b\":1}}").size
  end

  def test_too_many_query_params_is_a_bad_request
    qs = (0...1200).map { |i| "k#{i}=v" }.join("&")
    assert_raises(Rusp::BadRequest) { Rusp::Params.parse_query(qs, Rusp::Params.table) }
    assert_equal 900, Rusp::Params.parse_query((0...900).map { |i| "k#{i}=v" }.join("&"), Rusp::Params.table).size
  end

  def test_a_form_value_never_reads_as_json_null
    r = Rusp::Parser.new(8192, 1024).parse("GET /?t=%00null&u=x HTTP/1.1\r\nHost: t\r\n\r\n".b, 0)
    pr = Rusp::Params.new(r, nil)
    refute_nil pr[:t]
    assert_equal "x", pr[:u]
    j = Rusp::Parser.new(8192, 1024).parse("POST / HTTP/1.1\r\nHost: t\r\nContent-Type: application/json\r\nContent-Length: 10\r\n\r\n{\"t\":null}".b, 0)
    assert_nil Rusp::Params.new(j, nil)[:t] # JSON null still is nil
  end

  # ---- slowly sent bodies -------------------------------------------------------

  # A chunked body that arrives a few bytes at a time into one growing
  # buffer is resumed, not re-walked (and still decodes exactly).
  def test_chunked_body_grown_in_place_resumes
    pr = Rusp::Parser.new(8192, 1_000_000)
    full = +"POST /u HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n"
    want = +""
    200.times do |i|
      piece = "p#{i};"
      want << piece
      full << piece.bytesize.to_s(16) << ";ext=1\r\n" << piece << "\r\n"
    end
    full << "0\r\nTrailer: x\r\n\r\nGET /next HTTP/1.1\r\nHost: t\r\n\r\n"
    buf = "".b
    got = nil
    i = 0
    while i < full.bytesize
      buf << full.byteslice(i, 7).to_s
      i += 7
      got = pr.parse(buf, 0)
      break if got
      assert_equal 1, pr.status
    end
    refute_nil got
    assert_equal want, got.body
    buf << full.byteslice(i, full.bytesize - i).to_s if i < full.bytesize
    assert_equal "/next", pr.parse(buf, pr.next_off).path
  end

  # ---- views: XSS through JSON, URLs and attribute names ------------------------

  def test_json_is_safe_inside_script
    j = JSON.generate({ "a" => "</script><b>&\u2028\u2029\u201c" })
    assert_equal "{\"a\":\"\\u003c/script\\u003e\\u003cb\\u003e\\u0026\\u2028\\u2029\u201c\"}", j
    assert_equal "</script><b>&\u2028\u2029\u201c", JSON.parse(j)["a"]
    assert_equal "\"a\\u003cb\"", JSON.quote("a<b")
    assert_equal "x\\u003c/script\\u003e", Rusp.json_escape("x</script>")
  end

  def test_script_urls_never_reach_href
    assert_equal "#", Rusp.safe_href("javascript:alert(1)")
    assert_equal "#", Rusp.safe_href(" JaVa\tScRiPt:alert(1)")
    assert_equal "#", Rusp.safe_href("data:text/html,<script>x</script>")
    assert_equal "#", Rusp.safe_href("vbscript:x")
    assert_equal "https://example.com/a:b", Rusp.safe_href("https://example.com/a:b")
    assert_equal "/posts/1", Rusp.safe_href("/posts/1")
  end

  # redirect_to's same-host check: browsers drop TAB/CR/LF inside URLs, so
  # "/\t/evil.com" (?return_to=%2F%09%2Fevil.com) went to evil.com.
  def test_redirects_with_control_characters_are_not_same_host
    assert_equal true, Rusp.same_host_url?("/posts/1?a=b", "example.com")
    assert_equal false, Rusp.same_host_url?("//evil.com", "example.com")
    assert_equal false, Rusp.same_host_url?("/\t/evil.com", "example.com")
    assert_equal false, Rusp.same_host_url?("/\n/evil.com", "example.com")
    assert_equal false, Rusp.same_host_url?("/\r\n/evil.com", "example.com")
    assert_equal false, Rusp.same_host_url?("https://example.com\t.evil.com/", "example.com")
    assert_equal false, Rusp.same_host_url?("/\x00/evil.com", "example.com")
    assert_equal true, Rusp.same_host_url?("https://example.com/x", "example.com")
  end

  # The rate-limit table was direct-mapped: a colliding key reset another
  # key's window (fail open). Sets of 4 ways keep a busy key through
  # collisions, evicting the slot with the fewest hits.
  def test_rate_limit_counts_survive_collisions
    t = Rusp::RateLimitTable.rusp_rls_create
    a = 123_456_789
    10.times { Rusp::RateLimitTable.rusp_rls_hit(t, a, 7) }
    set = Rusp::RateLimitTable.rusp_rls_set_of(t, a)
    others = []
    k = 1
    while others.size < 6
      others << k if k != a && Rusp::RateLimitTable.rusp_rls_set_of(t, k) == set
      k += 1
    end
    # three fill the free ways, the rest evict each other (1 hit each), never a
    others.each { |o| assert_equal 1, Rusp::RateLimitTable.rusp_rls_hit(t, o, 7) }
    assert_equal 11, Rusp::RateLimitTable.rusp_rls_hit(t, a, 7), "a's count survived 6 colliding keys"
    # two hits make a key outrank the single-hit ones
    assert_equal 2, Rusp::RateLimitTable.rusp_rls_hit(t, others[5], 7)
    assert_equal 12, Rusp::RateLimitTable.rusp_rls_hit(t, a, 7)
    # a new window starts at 1, and key 0 is a key like any other
    assert_equal 1, Rusp::RateLimitTable.rusp_rls_hit(t, a, 8)
    assert_equal 1, Rusp::RateLimitTable.rusp_rls_hit(t, 0, 8)
    assert_equal 2, Rusp::RateLimitTable.rusp_rls_hit(t, 0, 8)
    assert_equal 0, Rusp::RateLimitTable.rusp_rls_hit(0, a, 8), "no table: no limit (as before)"
  end

  def test_attribute_names_from_data_are_dropped
    out = Rusp.tag_attributes({ "x onmouseover=alert(1) y" => "1", "class" => "a", "data" => { "ok" => "1", "a b" => "2" } })
    refute out.include?("onmouseover")
    refute out.include?("data-a b")
    assert out.include?("class=\"a\"")
    assert out.include?("data-ok=\"1\"")
  end

  def test_escaping_a_buffer_into_itself
    out = +"<a&b>"
    Rusp::Escape.html_into(out, out)
    assert_equal "<a&b>&lt;a&amp;b&gt;", out
  end

  # ---- uploads: temp files ------------------------------------------------------

  # The part Content-Type check lists # $ & (RFC 6838 token characters)
  # literally: written bare, "#$&" interpolated $& -- the three were left out
  # and the pattern was compiled again for every file part, never freed.
  def test_multipart_content_type_check_is_a_constant_pattern
    assert Rusp::Multipart.media_type?("application/x-a#b$c&d")
    assert Rusp::Multipart.media_type?("image/png; name=x")
    refute Rusp::Multipart.media_type?("image/png\r\nX-Evil: 1")
    body = "--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.png\"\r\nContent-Type: image/x-a#b\r\n\r\nPNG\r\n--B--\r\n"
    assert_equal "image/x-a#b", Rusp::Multipart.parse(body, "B").files[0].content_type
  end

  # Patterns built from Strings are compiled once and kept: the table
  # holds one entry per source however often it is asked for.
  def test_rusp_regexp_compiles_each_source_once
    src = "(?:\\A|&)ver=v?(\\d+)"
    first = Rusp.regexp(src)
    n = Rusp::REGEXPS.size
    500.times { assert Rusp.regexp(src).equal?(first) }
    assert_equal n, Rusp::REGEXPS.size
    assert_equal "3", "a=1&ver=v3".match(first)[1]
    assert Rusp.regexp("ABC", true).match?("xabcx")
  end

  def test_multipart_temp_files_are_private_and_removed_on_errors
    base = ENV["TMPDIR"].to_s
    base = ENV["TEMP"].to_s if base.empty? # (Windows)
    base = "/tmp" if base.empty?
    dir = base.chomp("/") + "/rusp-unit-uploads-" + SecureRandom.hex(4)
    Dir.mkdir(dir)
    old = ENV["TMPDIR"]
    ENV["TMPDIR"] = dir
    ENV["RUSP_UPLOAD_MEMORY_BYTES"] = "16"
    big = "x" * 100
    ok = "--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.bin\"\r\n\r\n#{big}\r\n--B--\r\n"
    m = Rusp::Multipart.parse(ok, "B")
    files = Dir.children(dir)
    assert_equal 1, files.size
    assert_equal "100600", File.stat(dir + "/" + files[0]).mode.to_s(8) unless RUBY_PLATFORM.include?("mingw") # (Windows: no POSIX modes)
    m.cleanup
    bad = "--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.bin\"\r\n\r\n#{big}\r\n--B\r\nX: y\r\n\r\nno name\r\n--B--\r\n"
    assert_raises(Rusp::BadRequest) { Rusp::Multipart.parse(bad, "B") }
    assert_equal 0, Dir.children(dir).size
    ENV.delete("RUSP_UPLOAD_MEMORY_BYTES")
    if old
      ENV["TMPDIR"] = old
    else
      ENV.delete("TMPDIR")
    end
    Dir.rmdir(dir)
  end

  # ---- telemetry C: SQL fingerprint buffer -----------------------------------------

  # A statement whose fingerprint reaches the end of the 1024-byte buffer
  # with " (1)" wrote its NUL one byte past it.
  def test_sql_fingerprint_stays_inside_its_buffer
    ok = true
    k = 1000
    while k < 1040
      sql = "a" * k + " (1) " + "b" * 50
      ok = false if Rusp::TelemetryNative.rusp_tm_sql_norm_check(sql, sql.bytesize) != 1
      k += 1
    end
    assert ok
  end

  # ---- found by the parser fuzzer -------------------------------------------------

  def test_absurd_accept_q_values_do_not_raise
    r = Rusp::Parser.new(8192, 1024).parse("GET / HTTP/1.1\r\nHost: t\r\nAccept: text/html;q=3e300, application/json;q=-1e400, text/plain;q=nan\r\n\r\n".b, 0)
    assert_equal :html, r.format
    r2 = Rusp::Parser.new(8192, 1024).parse("GET / HTTP/1.1\r\nHost: t\r\nAccept: text/html;q=0.1, application/json;q=33333333333333333333333333\r\n\r\n".b, 0)
    assert_equal :json, r2.format
  end

  def test_hmac_of_non_ascii_data
    a = Rusp.hmac_sha256_hex("k" * 70, "caf\u00e9 \u06e3")
    assert_equal 64, a.bytesize
    assert_equal a, Rusp.hmac_sha256_hex("k" * 70, "caf\u00e9 \u06e3".b)
  end

  # ---- image codec (lib/rusp/storage/image.rb) --------------------------------------

  def jseg(marker, data)
    n = data.bytesize + 2
    255.chr.b + marker.chr.b + (n >> 8).chr.b + (n & 255).chr.b + data.b
  end

  # 16384 x 3048, three components, `scans` DC scans without any data.
  def empty_scan_jpeg(scans)
    j = 255.chr.b + 216.chr.b
    j << jseg(0xDB, 0.chr.b + (1.chr.b * 64))
    j << jseg(0xC4, 0.chr.b + 1.chr.b + (0.chr.b * 15) + 0.chr.b)
    sof = 8.chr.b + (3048 >> 8).chr.b + (3048 & 255).chr.b + (16_384 >> 8).chr.b + 0.chr.b + 3.chr.b
    sof << 1.chr.b << 0x11.chr.b << 0.chr.b << 2.chr.b << 0x11.chr.b << 0.chr.b << 3.chr.b << 0x11.chr.b << 0.chr.b
    j << jseg(0xC2, sof)
    sos = 3.chr.b + 1.chr.b + 0.chr.b + 2.chr.b + 0.chr.b + 3.chr.b + 0.chr.b + 0.chr.b + 0.chr.b + 0.chr.b
    scans.times { j << jseg(0xDA, sos) }
    j << 255.chr.b << 217.chr.b
    j
  end

  # Every scan decoded every block of the frame from padding: a 4 KB file
  # took 15 s. A scan now stops where its data ends.
  def test_jpeg_scans_without_data_are_cheap
    t = Time.now
    Rusp::Image.resize(empty_scan_jpeg(300), 64, 64, "png")
    assert Time.now - t < 3.0
  end

  # A small file can describe a huge image; one call gets a memory budget.
  def test_image_memory_budget
    old = Rusp::Image.max_memory
    Rusp::Image.max_memory = 64 * 1024 * 1024 # the frame's coefficients alone are 300 MB
    assert_nil Rusp::Image.resize(empty_scan_jpeg(2), 64, 64, "png")
    Rusp::Image.max_memory = old
    assert_equal old, Rusp::Image.max_memory
  end

  # The public_only SSRF guard judged IPv6 forms that carry an IPv4
  # address as public: 64:ff9b::10.0.0.1 reaches 10.0.0.1 through NAT64
  # (an IPv6-only subnet with DNS64), ::10.0.0.1 and 6to4 likewise.
  def test_ssrf_guard_sees_ipv4_inside_ipv6
    v6 = lambda do |s|
      out = "".b
      s.split(":", -1).each { |g| out << [g.to_i(16)].pack("n") }
      out
    end
    ip = lambda { |b| Rusp::HTTPNative.rusp_ip_public(b, b.bytesize) }
    assert_equal 1, ip.call([93, 184, 216, 34].pack("C*"))
    [[10, 0, 0, 1], [127, 0, 0, 1], [169, 254, 169, 254], [198, 18, 0, 1], [192, 0, 0, 8], [203, 0, 113, 5]].each do |a|
      assert_equal 0, ip.call(a.pack("C*")), a.join(".")
    end
    assert_equal 1, ip.call(v6.call("2606:2800:220:1:248:1893:25c8:1946"))
    assert_equal 0, ip.call(v6.call("64:ff9b:0:0:0:0:a00:1")), "NAT64 of 10.0.0.1"
    assert_equal 1, ip.call(v6.call("64:ff9b:0:0:0:0:5db8:d822")), "NAT64 of a public address"
    assert_equal 0, ip.call(v6.call("0:0:0:0:0:0:a00:1")), "::10.0.0.1"
    assert_equal 0, ip.call(v6.call("0:0:0:0:0:ffff:7f00:1")), "::ffff:127.0.0.1"
    assert_equal 0, ip.call(v6.call("2002:a9fe:a9fe:0:0:0:0:1")), "6to4 of 169.254.169.254"
    assert_equal 0, ip.call(v6.call("64:ff9b:1:0:0:0:0:1")), "local-use NAT64"
    assert_equal 0, ip.call(v6.call("0:0:0:0:0:0:0:1"))
    assert_equal 0, ip.call(v6.call("fd00:0:0:0:0:0:0:1"))
    assert_equal 0, ip.call(v6.call("fec0:0:0:0:0:0:0:1"))
  end

  # Found by test/fuzz/parsers.rb: a filename* whose "%" is followed by a
  # digit and the first byte of a UTF-8 character made pct_decode match a
  # regexp on a split character -- ArgumentError, a 500 for any client.
  def test_filename_star_with_a_split_character_is_not_an_error
    body = "--XB\r\nContent-Disposition: form-data; name=\"f\"; filename*=UTF-8''a%9\u0328%41.txt\r\n\r\nv\r\n--XB--\r\n"
    m = Rusp::Multipart.parse(body.b, "XB")
    assert_equal 1, m.files.size + m.fields.size
    assert_equal "a%9\u0328A.txt", Rusp::Multipart.pct_decode("a%9\u0328%41.txt")
    m.cleanup
  end
end
