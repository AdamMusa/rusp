# Rusp::Parser: framing, pipelining, chunked bodies, limits, smuggling.
class HttpParserTest < Rusp::TestCase
  def parser(max_header = 8192, max_body = 1024)
    Rusp::Parser.new(max_header, max_body)
  end

  # Every HTTP/1.1 request carries one Host field (a request without it
  # is a 400): added to each head that has none.
  def req(s)
    b = s.b
    return b if b.downcase.include?("\r\nhost:")
    b.gsub(" HTTP/1.1\r\n".b, " HTTP/1.1\r\nHost: t\r\n".b)
  end

  def test_simple_get
    pr = parser
    r = pr.parse(req("GET /notes?x=1&y=%20 HTTP/1.1\r\nHost: a\r\nAccept: text/html\r\n\r\n"), 0)
    refute_nil r
    assert_equal "GET", r.request_method
    assert_equal "/notes", r.path
    assert_equal "x=1&y=%20", r.query_string
    assert_equal "HTTP/1.1", r.version
    assert r.keep_alive
    assert_equal "a", r.headers["host"]
    assert_equal "text/html", r["Accept"]
    assert_equal "", r.body
    assert_equal " ", r.query_params["y"]
  end

  # Turbo's hover prefetch (X-Sec-Purpose) and browsers' speculation rules
  # (Sec-Purpose) mark a page fetched ahead of a click.
  def test_prefetch_requests_are_identifiable
    pr = parser
    assert pr.parse(req("GET /a HTTP/1.1\r\nX-Sec-Purpose: prefetch\r\n\r\n"), 0).prefetch?
    assert parser.parse(req("GET /a HTTP/1.1\r\nSec-Purpose: prefetch;prerender\r\n\r\n"), 0).prefetch?
    refute parser.parse(req("GET /a HTTP/1.1\r\nAccept: text/html\r\n\r\n"), 0).prefetch?
  end

  def test_post_with_content_length
    pr = parser
    data = req("POST /x HTTP/1.1\r\nContent-Length: 5\r\nContent-Type: application/x-www-form-urlencoded; charset=utf-8\r\n\r\nhello")
    r = pr.parse(data, 0)
    assert_equal "hello", r.body
    assert_equal data.bytesize, pr.next_off
    assert_equal "application/x-www-form-urlencoded", r.content_type
  end

  def test_pipelined_requests_are_parsed_one_after_another
    pr = parser
    data = req("GET /a HTTP/1.1\r\n\r\nPOST /b HTTP/1.1\r\nContent-Length: 2\r\n\r\nhiGET /c HTTP/1.1\r\n\r\n")
    a = pr.parse(data, 0)
    assert_equal "/a", a.path
    b = pr.parse(data, pr.next_off)
    assert_equal "/b", b.path
    assert_equal "hi", b.body
    c = pr.parse(data, pr.next_off)
    assert_equal "/c", c.path
    assert_equal data.bytesize, pr.next_off
  end

  def test_stray_crlf_between_pipelined_requests
    pr = parser
    data = req("GET /a HTTP/1.1\r\n\r\n\r\n\r\nGET /b HTTP/1.1\r\n\r\n")
    pr.parse(data, 0)
    b = pr.parse(data, pr.next_off)
    refute_nil b
    assert_equal "/b", b.path
  end

  def test_every_split_point_waits_for_more_bytes
    full = "POST /split HTTP/1.1\r\nHost: x\r\nContent-Length: 11\r\n\r\nhello world"
    i = 1
    while i < full.bytesize
      pr = parser
      assert_nil pr.parse(req(full[0, i].to_s), 0)
      assert_equal 1, pr.status, "split at #{i}"
      i += 1
    end
    pr = parser
    assert_equal "hello world", pr.parse(req(full), 0).body
  end

  def test_chunked_body
    pr = parser
    data = req("POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=1\r\nhello\r\n6\r\n world\r\n0\r\n\r\nGET /n HTTP/1.1\r\n\r\n")
    r = pr.parse(data, 0)
    refute_nil r
    assert_equal "hello world", r.body
    n = pr.parse(data, pr.next_off)
    assert_equal "/n", n.path
  end

  def test_chunked_body_with_trailers
    pr = parser
    data = req("POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\nX-Trailer: 1\r\n\r\n")
    r = pr.parse(data, 0)
    assert_equal "abc", r.body
    assert_equal data.bytesize, pr.next_off
  end

  def test_chunked_every_split_point_waits
    full = "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\nA\r\n0123456789\r\n0\r\n\r\n"
    i = 1
    while i < full.bytesize
      pr = parser
      assert_nil pr.parse(req(full[0, i].to_s), 0)
      assert_equal 1, pr.status, "split at #{i}"
      i += 1
    end
    assert_equal "hello0123456789", parser.parse(req(full), 0).body
  end

  def test_bad_chunk_size_is_400
    pr = parser
    assert_nil pr.parse(req("POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\nhello\r\n0\r\n\r\n"), 0)
    assert_equal 400, pr.status
  end

  def test_chunk_data_must_end_with_crlf
    pr = parser
    assert_nil pr.parse(req("POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabcXY0\r\n\r\n"), 0)
    assert_equal 400, pr.status
  end

  def test_endless_chunk_size_line_is_refused
    pr = parser(8192, 1024)
    assert_nil pr.parse(req("POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n" + ("1" * 5000)), 0)
    assert_equal 400, pr.status
  end

  def test_endless_trailer_is_refused
    pr = parser(1024, 1024)
    assert_nil pr.parse(req("POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nX: " + ("a" * 5000)), 0)
    assert_equal 431, pr.status
  end

  def test_huge_chunk_size_is_413
    pr = parser
    assert_nil pr.parse(req("POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n" + ("A" * 40) + "\r\nxx"), 0)
    assert_equal 413, pr.status
    r = parser.parse(req("POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0000000000000000000003\r\nabc\r\n0\r\n\r\n"), 0)
    assert_equal "abc", r.body
  end

  def test_chunked_body_over_the_limit_is_413
    pr = parser(8192, 8)
    assert_nil pr.parse(req("POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n5\r\nworld\r\n0\r\n\r\n"), 0)
    assert_equal 413, pr.status
  end

  def test_body_over_the_limit_is_413
    pr = parser(8192, 10)
    assert_nil pr.parse(req("POST /x HTTP/1.1\r\nContent-Length: 11\r\n\r\n"), 0)
    assert_equal 413, pr.status
  end

  def test_huge_content_length_is_413
    pr = parser
    assert_nil pr.parse(req("POST /x HTTP/1.1\r\nContent-Length: 99999999999999999999999999\r\n\r\n"), 0)
    assert_equal 413, pr.status
  end

  def test_headers_over_the_limit_are_431
    pr = parser(64, 1024)
    assert_nil pr.parse(req("GET / HTTP/1.1\r\nX-Long: " + ("a" * 100) + "\r\n\r\n"), 0)
    assert_equal 431, pr.status
    pr2 = parser(64, 1024)
    assert_nil pr2.parse(req("GET / HTTP/1.1\r\nX-Long: " + ("a" * 100)), 0)
    assert_equal 431, pr2.status
  end

  def test_both_framings_are_refused
    pr = parser
    assert_nil pr.parse(req("POST /x HTTP/1.1\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"), 0)
    assert_equal 400, pr.status
  end

  def test_conflicting_content_lengths_are_refused
    pr = parser
    assert_nil pr.parse(req("POST /x HTTP/1.1\r\nContent-Length: 3\r\nContent-Length: 4\r\n\r\nabcd"), 0)
    assert_equal 400, pr.status
    pr2 = parser
    refute_nil pr2.parse(req("POST /x HTTP/1.1\r\nContent-Length: 3\r\nContent-Length: 3\r\n\r\nabc"), 0)
  end

  def test_malformed_content_length_is_400
    ["-1", "1 2", "0x10", "", "+5"].each do |v|
      pr = parser
      assert_nil pr.parse(req("POST /x HTTP/1.1\r\nContent-Length: #{v}\r\n\r\n"), 0)
      assert_equal 400, pr.status, "Content-Length: #{v.inspect}"
    end
  end

  def test_whitespace_before_the_colon_of_a_framing_header_is_400
    pr = parser
    assert_nil pr.parse(req("POST /x HTTP/1.1\r\nContent-Length : 5\r\n\r\nhello"), 0)
    assert_equal 400, pr.status
    pr2 = parser
    assert_nil pr2.parse(req("POST /x HTTP/1.1\r\nTransfer-Encoding\t: chunked\r\n\r\n0\r\n\r\n"), 0)
    assert_equal 400, pr2.status
  end

  def test_unknown_transfer_coding_is_501
    pr = parser
    assert_nil pr.parse(req("POST /x HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n"), 0)
    assert_equal 501, pr.status
  end

  # Chunk lines, trailers and Transfer-Encoding read the same way by any
  # proxy in front, or refused (request smuggling).
  def test_lenient_chunk_framing_is_refused
    te = "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"
    [
      "5;a\nb\r\nhello\r\n0\r\n\r\n",          # bare LF in an extension
      "5;\x01\r\nhello\r\n0\r\n\r\n",          # control byte in an extension
      " 5\r\nhello\r\n0\r\n\r\n",              # leading whitespace
      "5 x\r\nhello\r\n0\r\n\r\n",             # junk after the size
      "5 \n\r\nhello\r\n0\r\n\r\n",            # BWS then a bare LF
      "0\r\nX: y\n\nGET /p HTTP/1.1\r\n\r\n",  # bare LF in the trailer
      "0\r\nX: y\rZ\r\n\r\n",                  # bare CR in the trailer
      "0\r\n folded\r\n\r\n",                  # obs-fold in the trailer
      "0\r\nno colon\r\n\r\n"                  # not a field line
    ].each do |body|
      pr = parser
      assert_nil pr.parse(req(te + body), 0), body.inspect
      assert_equal 400, pr.status, body.inspect
    end
    r = parser.parse(req(te + "5 ;a=b\r\nhello\r\n0\t\r\nX-T: v\r\n\r\n"), 0)
    assert_equal "hello", r.body
    pr = parser
    assert_nil pr.parse(req("POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"), 0)
    assert_equal 400, pr.status
    pr = parser
    assert_nil pr.parse(req("POST /c HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"), 0)
    assert_equal 400, pr.status
  end

  def test_versions
    pr = parser
    r = pr.parse(req("GET / HTTP/1.0\r\n\r\n"), 0)
    assert_equal "HTTP/1.0", r.version
    refute r.keep_alive
    r2 = parser.parse(req("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n"), 0)
    assert r2.keep_alive
    r3 = parser.parse(req("GET / HTTP/1.1\r\nConnection: close\r\n\r\n"), 0)
    refute r3.keep_alive
    ["HTTP/2.0", "HTTP/1.2", "HTTP/1.10", "HTTP/1", "FOO/1.1", "http/1.1"].each do |v|
      p2 = parser
      assert_nil p2.parse(req("GET / #{v}\r\n\r\n"), 0)
      assert_includes [400, 505], p2.status, v
    end
  end

  def test_malformed_request_lines_are_400
    ["GET\r\n\r\n", "GET /\r\n\r\n", " / HTTP/1.1\r\n\r\n", "GET  HTTP/1.1\r\n\r\n", "GET nope HTTP/1.1\r\n\r\n",
     "\r\n\r\n"].each do |line|
      pr = parser
      assert_nil pr.parse(req(line), 0), line.inspect
      assert_includes [1, 400, 505], pr.status, line.inspect
    end
    pr = parser
    assert_nil pr.parse(req("GET nope HTTP/1.1\r\n\r\n"), 0)
    assert_equal 400, pr.status
  end

  def test_a_method_must_be_a_token
    pr = parser
    assert_nil pr.parse(req("PA\x04\xABTCH /x HTTP/1.1\r\n\r\n"), 0)
    assert_equal 400, pr.status
    pr2 = parser
    assert_nil pr2.parse(req("G(T /x HTTP/1.1\r\n\r\n"), 0)
    assert_equal 400, pr2.status
    assert_equal Encoding::UTF_8, parser.parse(req("M-SEARCH * HTTP/1.1\r\n\r\n"), 0).request_method.encoding
  end

  def test_header_values_are_utf8_unless_invalid
    r = parser.parse(req("GET / HTTP/1.1\r\nX-A: caf\xC3\xA9\r\nX-B: \xff\xfe\r\n\r\n"), 0)
    assert_equal "caf\u00e9", r["x-a"]
    assert_equal Encoding::UTF_8, r["x-a"].encoding
    assert_equal Encoding::BINARY, r["x-b"].encoding
    assert_equal "\xff\xfe".b, r["x-b"]
  end

  def test_asterisk_target_and_unusual_verbs
    r = parser.parse(req("OPTIONS * HTTP/1.1\r\n\r\n"), 0)
    assert_equal "*", r.target
    r2 = parser.parse(req("PROPFIND /dav HTTP/1.1\r\n\r\n"), 0)
    assert_equal "PROPFIND", r2.request_method
  end

  def test_utf8_path_and_binary_body
    data = "POST /café HTTP/1.1\r\nHost: t\r\nContent-Length: 3\r\n\r\n".b + "\xff\x00\xfe".b
    r = parser.parse(data, 0)
    assert_equal "/café", r.path
    assert_equal 3, r.body.bytesize
  end

  # RFC 9112 3.2: Host is required in HTTP/1.1 and allowed once.
  def test_host_field_required_once
    pr = parser
    assert_nil pr.parse("GET / HTTP/1.1\r\nAccept: */*\r\n\r\n".b, 0)
    assert_equal 400, pr.status
    pr2 = parser
    assert_nil pr2.parse("GET / HTTP/1.1\r\nHost: a\r\nhOsT: b\r\n\r\n".b, 0)
    assert_equal 400, pr2.status
    pr3 = parser
    assert_nil pr3.parse("GET / HTTP/1.0\r\nHost: a\r\nHost: b\r\n\r\n".b, 0)
    assert_equal 400, pr3.status
    refute_nil parser.parse("GET / HTTP/1.0\r\n\r\n".b, 0)
    refute_nil parser.parse("GET / HTTP/1.1\r\nHOST: a\r\n\r\n".b, 0)
    refute_nil parser.parse("GET / HTTP/1.1\r\nX-Host: a\r\nHosts: b\r\nHost:\r\n\r\n".b, 0) # an empty value is allowed
    $rusp_require_host = false # RUSP_REQUIRE_HOST=0
    refute_nil parser.parse("GET / HTTP/1.1\r\n\r\n".b, 0)
    pr4 = parser
    assert_nil pr4.parse("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n".b, 0)
    assert_equal 400, pr4.status
    $rusp_require_host = true
  end

  def test_header_lookup_is_case_insensitive_and_lazy
    r = parser.parse(req("GET / HTTP/1.1\r\nX-Thing:  spaced value  \r\nCookie: a=1; b=2\r\n\r\n"), 0)
    assert_equal "spaced value", r["x-thing"]
    assert_equal "a=1; b=2", r["COOKIE"]
    assert_nil r["missing"]
  end
end
