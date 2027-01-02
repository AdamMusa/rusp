# Rusp::Params and Rusp::Response serialization.
class ParamsTest < Rusp::TestCase
  def request(raw)
    raw = raw.b.sub(" HTTP/1.1\r\n".b, " HTTP/1.1\r\nHost: t\r\n".b) unless raw.b.downcase.include?("\r\nhost:")
    Rusp::Parser.new(65536, 65536).parse(raw.b, 0)
  end

  def test_parse_query_and_unescape
    t = Rusp::Params.parse_query("a=1&b=two+words&c=%E2%9C%93&d&&e=%zz&f=", Rusp::Params.table)
    assert_equal "1", t["a"]
    assert_equal "two words", t["b"]
    assert_equal "✓", t["c"]
    assert_equal "", t["d"]
    assert_equal "%zz", t["e"]
    assert_equal "", t["f"]
    assert_equal "100%", Rusp::Params.unescape("100%")
    assert_equal "a%2", Rusp::Params.unescape("a%2")
  end

  def test_escape_round_trip
    s = "a b/c?d=e&fé"
    assert_equal s, Rusp::Params.unescape(Rusp::Params.escape(s))
    assert_equal "a%20b", Rusp::Params.escape("a b")
  end

  def test_form_body_query_and_path_params_merge
    r = request("POST /x?q=search&id=fromquery HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 30\r\n\r\npost%5Btitle%5D=Hi&post%5Bn%5D=3")
    rp = Rusp::Params.table
    rp["id"] = "7"
    p = Rusp::Params.new(r, rp)
    assert_equal "search", p[:q]
    assert_equal "7", p["id"], "path params win"
    post = p.require(:post)
    assert_equal "Hi", post[:title]
    allowed = post.permit(:title)
    assert_equal "Hi", allowed[:title]
    assert_nil allowed[:n]
  end

  def test_json_body_is_flattened
    body = "{\"post\":{\"title\":\"T\",\"n\":3,\"ok\":true,\"tags\":[\"a\"],\"none\":null}}"
    r = request("POST /x HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}")
    p = Rusp::Params.new(r, nil)
    post = p.require(:post)
    assert_equal "T", post[:title]
    assert_equal "3", post[:n]
    assert_equal "true", post[:ok]
    assert_equal "[\"a\"]", post[:tags]
    assert_nil post[:none] # JSON null reads as nil
    assert post.key?(:none)
  end

  def json_request(body, target = "/x")
    request("POST #{target} HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}")
  end

  # The C decoder (ParamsNative) answers single reads; the Ruby table
  # (to_unsafe_h) must agree with every one of them.
  def test_c_decoded_reads_match_the_ruby_table
    body = "{\"article\":{\"title\":\"T \\u00e9\",\"n\":-0,\"f\":1.50,\"big\":12345678901234567890123,\"ok\":false,\"tags\":[1, \"a\"],\"none\":null},\"article[title]\":\"later\",\"d\":1,\"d\":2} // c"
    p = Rusp::Params.new(json_request(body, "/x?page=3&d=q"), nil)
    assert p.arena, "a JSON body is decoded in C"
    a = p.require(:article)
    assert_equal "later", a[:title], "the last assignment of a key wins, as in the table"
    assert_equal "0", a[:n]
    assert_equal "1.5", a[:f]
    assert_equal "12345678901234567890123", a[:big]
    assert_equal "false", a[:ok]
    assert_equal "[1,\"a\"]", a[:tags]
    assert_nil a[:none]
    assert a.key?(:none)
    assert !a.key?(:missing)
    assert_equal "3", p[:page]
    assert_equal "q", p[:d], "the query string comes after the body"
    allowed = a.permit(:title, :n, :none, :missing)
    assert allowed.permitted?
    assert_equal ["title", "n", "none"], allowed.to_h.keys
    assert_nil allowed[:none]
    # the same, from the Ruby table
    q = Rusp::Params.new(json_request(body, "/x?page=3&d=q"), nil)
    t = q.to_unsafe_h
    assert_equal t["article[title]"], p[:"article[title]"]
    assert_equal q.require(:article).to_unsafe_h, a.to_unsafe_h
    assert_equal t.size, p.size
  end

  def test_c_decoded_require_follows_the_ruby_sub_keys
    body = "{\"p\":{\"t\":1,\"x]\":2},\"p[t]\":3,\"p[]\":4}"
    p = Rusp::Params.new(json_request(body), nil)
    sub = p.require(:p)
    assert_equal "3", sub[:t]
    assert_equal "2", sub["x]"]
    assert_equal({ "t" => "3", "x]" => "2" }, sub.to_unsafe_h)
    assert_raises(Rusp::ParameterMissing) { p.require(:t) }
    assert_raises(Rusp::ParameterMissing) { Rusp::Params.new(json_request("{\"p\":\"scalar\"}"), nil).require(:p) }
  end

  def test_repeated_object_keys_fall_back_to_ruby
    body = "{\"a\":{\"x\":1},\"a\":{\"y\":2}}"
    p = Rusp::Params.new(json_request(body), nil)
    assert_nil p.arena, "C declines: the Ruby Hash keeps only the last object"
    a = p.require(:a)
    assert_nil a[:x]
    assert_equal "2", a[:y]
  end

  def test_form_and_query_decoded_in_c_with_path_params
    r = request("POST /x?q=search&id=fromquery&n=%00null HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 30\r\n\r\npost%5Btitle%5D=Hi&post%5Bn%5D=3")
    rp = Rusp::Params.table
    rp["id"] = "7"
    p = Rusp::Params.new(r, rp)
    assert p.arena
    assert_equal "7", p[:id]
    assert_equal "search", p.fetch(:q)
    assert_equal "\uFFFDnull", p[:n], "a URL never gives nil"
    assert_equal "Hi", p.require(:post).permit(:title)[:title]
    bad = request("GET /x?a=%ff HTTP/1.1\r\n\r\n")
    assert_raises(Rusp::BadRequest) { Rusp::Params.new(bad, nil)[:a] }
  end

  def test_malformed_json_is_a_bad_request
    r = request("POST /x HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 5\r\n\r\n{nope")
    assert_raises(Rusp::BadRequest) { Rusp::Params.new(r, nil)[:x] }
  end

  def test_require_missing_and_fetch
    p = Rusp::Params.wrap(Rusp::Params.table)
    assert_raises(Rusp::ParameterMissing) { p.require(:post) }
    assert_raises(Rusp::ParameterMissing) { p.fetch(:x) }
    assert_equal "d", p.fetch(:x, "d")
  end

  def test_expect
    p = Rusp::Params.wrap(Rusp::Params.parse_query("id=7&post%5Btitle%5D=Hi&post%5Bbody%5D=Text&post%5Badmin%5D=1", Rusp::Params.table))
    assert_equal "7", p.expect(:id)
    post = p.expect(post: [:title, :body])
    assert_equal "Hi", post[:title]
    assert_equal "Text", post[:body]
    assert_nil post[:admin]
    assert_raises(Rusp::ParameterMissing) { p.expect(:missing) }
    assert_raises(Rusp::ParameterMissing) { p.expect(other: [:x]) }
  end

  # Mass assignment checks Params only: a Hash of unpermitted params went
  # straight through (Model.new(params.require(:user).to_h) took admin=1).
  def test_to_h_needs_permitted_params
    p = Rusp::Params.wrap(Rusp::Params.parse_query("user%5Bname%5D=a&user%5Badmin%5D=1", Rusp::Params.table))
    u = p.require(:user)
    assert_raises(Rusp::ForbiddenAttributesError) { u.to_h }
    assert_equal "1", u.to_unsafe_h["admin"]
    h = u.permit(:name).to_h
    assert_equal "a", h["name"]
    assert_nil h["admin"]
  end

  # A path segment decodes like a query value: never the JSON-null marker,
  # and invalid UTF-8 is a 400.
  def test_path_segment_values
    assert_equal Rusp::Params::NULL_TEXT, Rusp::Router.segment_value("%00null")
    assert_equal "a b", Rusp::Router.segment_value("a%20b")
    assert_raises(Rusp::BadRequest) { Rusp::Router.segment_value("%FF") }
  end
end

class ResponseTest < Rusp::TestCase
  DATE = "Server: Rusp\r\nDate: Thu, 01 Jan 2026 00:00:00 GMT\r\n"

  # (ParamsTest's helper: a parsed request)
  def request(raw)
    ParamsTest.new.request(raw)
  end

  def wire(r, keep = true, head = false)
    out = +"".b
    r.write_to(out, DATE, keep, head)
    out
  end

  def test_plain_200
    r = Rusp::Response.new
    r.body = "hi"
    # Default security headers (Rusp.security_headers) follow the Date line.
    sec = "X-Content-Type-Options: nosniff\r\nX-Frame-Options: SAMEORIGIN\r\nReferrer-Policy: strict-origin-when-cross-origin\r\n" \
          "Content-Security-Policy: base-uri 'self'; object-src 'none'\r\nPermissions-Policy: camera=(), microphone=(), geolocation=()\r\n"
    assert_equal "HTTP/1.1 200 OK\r\n#{DATE}#{sec}Content-Type: text/plain; charset=utf-8\r\nContent-Length: 2\r\n\r\nhi", wire(r)
  end

  def test_content_length_counts_bytes
    r = Rusp::Response.new
    r.body = "café"
    assert_match "Content-Length: 5\r\n", wire(r)
  end

  def test_head_omits_the_body_but_keeps_the_length
    r = Rusp::Response.new
    r.body = "hello"
    w = wire(r, true, true)
    assert_match "Content-Length: 5", w
    assert w.end_with?("\r\n\r\n")
  end

  def test_bodyless_statuses
    [204, 304].each do |code|
      r = Rusp::Response.new
      r.status = code
      r.body = "ignored"
      w = wire(r)
      refute_match "Content-Length", w
      refute_match "ignored", w
      assert w.end_with?("\r\n\r\n"), code.to_s
    end
  end

  def test_headers_cookies_and_close
    r = Rusp::Response.new
    r.status = 302
    r.content_type = ""
    r.headers["Location"] = "/x"
    r.add_cookie("a=1; Path=/")
    r.add_cookie("b=2; Path=/")
    w = wire(r, false)
    assert w.start_with?("HTTP/1.1 302 Found\r\n")
    assert_match "Location: /x\r\n", w
    assert_match "Set-Cookie: a=1; Path=/\r\nSet-Cookie: b=2; Path=/\r\n", w
    assert_match "Connection: close\r\n\r\n", w
    refute_match "\r\nContent-Type:", w # (X-Content-Type-Options is a different header)
  end

  # cookies.signed.permanent[:id] = { value: 5, httponly: true, same_site: :lax }
  # (what an authentication generator writes), cookies.permanent,
  # and the Hash form through the signed and encrypted jars.
  def test_permanent_and_hash_form_cookie_jars
    r = Rusp::Response.new
    c = Rusp::Cookies.new(request("GET / HTTP/1.1\r\n\r\n"), r)
    c.signed.permanent[:session_id] = { value: 5, httponly: true, same_site: :lax }
    c.permanent[:theme] = "dark"
    c.permanent.signed[:who] = "ann"
    c.encrypted[:token] = { value: "t0k", expires_in: 60, secure: true }
    w = wire(r, false)
    line = w[/Set-Cookie: session_id=[^\r]*/].to_s
    assert_match "; Max-Age=#{20 * 365 * 86400}; HttpOnly", line
    assert_match "SameSite=Lax", line
    refute_match "value", line, "the value, not the Hash"
    assert_match "Set-Cookie: theme=dark; Path=/; Max-Age=#{20 * 365 * 86400}; HttpOnly; SameSite=Lax\r\n", w
    assert_match(/Set-Cookie: who=[^\r]*Max-Age=#{20 * 365 * 86400}/, w)
    assert_match(/Set-Cookie: token=[^\r]*; Max-Age=60; HttpOnly; Secure; SameSite=Lax/, w)
    assert_equal "5", c.signed[:session_id], "read back through the jar"
    assert_equal "ann", c.signed[:who]
    assert_equal "t0k", c.encrypted[:token]
  end

  def test_status_lines_and_codes
    assert_equal "HTTP/1.1 422 Unprocessable Content\r\n", Rusp.status_line(422)
    assert_equal "HTTP/1.1 599 Unknown\r\n", Rusp.status_line(599)
    assert_equal 422, Rusp::Response.code_for(:unprocessable_entity)
    assert_equal 201, Rusp::Response.code_for(201)
    assert_raises(ArgumentError) { Rusp::Response.code_for(:no_such_status) }
  end

  def test_test_response_parses_the_wire_format
    r = Rusp::Response.new
    r.status = 201
    r.body = "{\"a\":1}"
    r.content_type = Rusp::CT_JSON
    r.add_cookie("s=v; HttpOnly")
    tr = Rusp::TestResponse.new(wire(r), false)
    assert_equal 201, tr.status
    assert_equal "{\"a\":1}", tr.body
    assert_equal Rusp::CT_JSON, tr.content_type
    assert_equal ["s=v; HttpOnly"], tr.set_cookies
  end

  # Range: one range only; numbers past 64 bits clamp (Integer overflow
  # raised: a 500 per request) instead of failing.
  def test_byte_range_edges
    assert_equal [0, 9], Rusp.byte_range("bytes=0-9", 100)
    assert_equal [90, 99], Rusp.byte_range("bytes=-10", 100)
    assert_equal [0, 99], Rusp.byte_range("bytes=-1000", 100)
    assert_equal [50, 99], Rusp.byte_range("bytes=50-", 100)
    assert_equal [50, 99], Rusp.byte_range("bytes=50-99999", 100)
    assert_equal [-1, -1], Rusp.byte_range("bytes=100-", 100)
    assert_equal [-1, -1], Rusp.byte_range("bytes=9-3", 100)
    assert_equal [], Rusp.byte_range("bytes=0-1,2-3", 100)
    assert_equal [], Rusp.byte_range("bytes=-", 100)
    assert_equal [], Rusp.byte_range("items=0-1", 100)
    assert_equal [-1, -1], Rusp.byte_range("bytes=99999999999999999999-", 100)
    assert_equal [5, 99], Rusp.byte_range("bytes=5-99999999999999999999999999", 100)
    assert_equal [0, 99], Rusp.byte_range("bytes=-99999999999999999999", 100)
    assert_equal [5, 7], Rusp.byte_range("bytes=000000000000000000000005-0000000000000000000007", 100)
  end
end
