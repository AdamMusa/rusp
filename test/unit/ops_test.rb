# Credentials, logging helpers, .env parsing and the test DSL's helpers.
class CredentialsTest < Rusp::TestCase
  KEY = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"

  def test_round_trip
    blob = Rusp::Credentials.encrypt("api_key: s3cret\n", KEY)
    assert_equal 3, blob.split("--").size
    assert_equal "api_key: s3cret\n", Rusp::Credentials.decrypt(blob, KEY)
    refute_equal blob, Rusp::Credentials.encrypt("api_key: s3cret\n", KEY), "a fresh IV every time"
  end

  def test_wrong_key_or_tampering_is_detected
    blob = Rusp::Credentials.encrypt("a: 1\n", KEY)
    other = "f" * 64
    assert_raises(Rusp::CredentialsError) { Rusp::Credentials.decrypt(blob, other) }
    parts = blob.split("--")
    ct = Base64.strict_decode64(parts[0].to_s)
    ct.setbyte(0, ct.getbyte(0) ^ 1)
    forged = Base64.strict_encode64(ct) + "--" + parts[1].to_s + "--" + parts[2].to_s
    assert_raises(Rusp::CredentialsError) { Rusp::Credentials.decrypt(forged, KEY) }
    assert_raises(Rusp::CredentialsError) { Rusp::Credentials.decrypt("garbage", KEY) }
    assert_raises(Rusp::CredentialsError) { Rusp::Credentials.decrypt(blob, "short") }
  end

  def test_parse_flat_and_nested
    h = Rusp::Credentials.parse("# secrets\napi_key: abc\nquoted: \"x y\"\naws:\n  access_key_id: AK\n  secret: 'S # not a comment'\nafter: 1 # comment\n")
    assert_equal "abc", h["api_key"]
    assert_equal "x y", h["quoted"]
    assert_equal "AK", h["aws.access_key_id"]
    assert_equal "S # not a comment", h["aws.secret"]
    assert_equal "1", h["after"]
  end

  def test_store_reads_the_embedded_file
    ENV["RUSP_MASTER_KEY"] = KEY
    Rusp::Credentials.embed(Rusp::Credentials.encrypt("api_key: k1\nsmtp:\n  password: pw\n", KEY))
    assert_equal "k1", Rusp.credentials[:api_key]
    assert_equal "pw", Rusp.credentials.dig(:smtp, :password)
    assert_nil Rusp.credentials[:missing]
    assert_raises(Rusp::CredentialsError) { Rusp.credentials.fetch(:missing) }
    ENV["RUSP_MASTER_KEY"] = ""
  end

  def test_generated_keys
    k = Rusp::Credentials.generate_key
    assert_match(/\A[0-9a-f]{64}\z/, k)
    refute_equal k, Rusp::Credentials.generate_key
  end
end

class LoggingTest < Rusp::TestCase
  def request(extra)
    Rusp::Parser.new(65536, 65536).parse("GET / HTTP/1.1\r\nHost: t\r\n#{extra}\r\n".b, 0)
  end

  def test_request_ids
    assert_equal "abc-123", Rusp::Logging.request_id(request("X-Request-Id: abc-123\r\n"))
    a = Rusp::Logging.request_id(request(""))
    b = Rusp::Logging.request_id(request("X-Request-Id: bad id with spaces\r\n"))
    refute_equal a, b
    assert_match(/\A[0-9a-f]{8}-[0-9a-z]+\z/, a)
    long = Rusp::Logging.request_id(request("X-Request-Id: #{"a" * 200}\r\n"))
    refute_equal "a" * 200, long
  end

  def test_levels
    assert_equal Rusp::Logging::DEBUG, Rusp::Logging.level_from("debug")
    assert_equal Rusp::Logging::WARN, Rusp::Logging.level_from("WARN")
    assert_equal Rusp::Logging::ERROR, Rusp::Logging.level_from("fatal")
    assert_equal Rusp::Logging::INFO, Rusp::Logging.level_from("bogus")
    assert_equal Rusp::Logging::WARN, Rusp::Logging.level, "warn under RUSP_ENV=test"
  end

  def test_dotenv
    path = "tmp-unit-dotenv-#{Rusp::Native.rusp_getpid}.env"
    File.write(path, "# comment\nRUSP_UNIT_A=1\nexport RUSP_UNIT_B=\"two words\"\nRUSP_UNIT_C='lit $x'\nRUSP_UNIT_D=x # trailing\nnot a line\nRUSP_UNIT_PRESET=new\n")
    ENV["RUSP_UNIT_PRESET"] = "old"
    n = Rusp::DotEnv.load(path)
    File.delete(path)
    assert_equal 4, n
    assert_equal "1", ENV["RUSP_UNIT_A"]
    assert_equal "two words", ENV["RUSP_UNIT_B"]
    assert_equal "lit $x", ENV["RUSP_UNIT_C"]
    assert_equal "x", ENV["RUSP_UNIT_D"]
    assert_equal "old", ENV["RUSP_UNIT_PRESET"], "never overrides the environment"
    assert_equal 0, Rusp::DotEnv.load("no-such-file.env")
  end
end

class TestingHelpersTest < Rusp::TestCase
  def test_encode_params
    s = Rusp::Testing.encode_params({ note: { title: "a b", pinned: true }, tags: ["x", "y"], n: 3, z: nil })
    assert_equal "note%5Btitle%5D=a%20b&note%5Bpinned%5D=true&tags%5B%5D=x&tags%5B%5D=y&n=3&z=", s
  end

  def test_page_text
    t = Rusp::Testing.page_text("<p>Tom &amp; <b>Jerry</b>&#39;s</p>\n<script>var x = '<p>';</script>  <i>x</i>")
    assert_equal "Tom & Jerry 's x", t
  end

  def test_status_matching
    assert Rusp::Testing.status_matches?(:success, 204)
    assert Rusp::Testing.status_matches?(:redirect, 303)
    assert Rusp::Testing.status_matches?(:missing, 404)
    assert Rusp::Testing.status_matches?(:error, 500)
    assert Rusp::Testing.status_matches?(:unprocessable_entity, 422)
    assert Rusp::Testing.status_matches?(201, 201)
    refute Rusp::Testing.status_matches?(:success, 302)
    refute Rusp::Testing.status_matches?(:bogus, 200)
  end

  def test_path_of
    assert_equal "/a?b=1", Rusp::Testing.path_of("http://www.example.com/a?b=1")
    assert_equal "/", Rusp::Testing.path_of("https://example.com")
    assert_equal "/x", Rusp::Testing.path_of("/x")
  end

  def test_signed_session_cookie_round_trip
    jar = Rusp::Testing.string_table
    tok = Rusp::Testing.ensure_csrf(jar)
    refute_empty tok
    assert_equal tok, Rusp::Testing.ensure_csrf(jar), "stable once minted"
    assert_equal tok, Rusp::Testing.session_data(jar["_rusp_session"].to_s)["_csrf_token"]
    assert_empty Rusp::Testing.session_data(jar["_rusp_session"].to_s + "x")
  end

  def test_store_cookie
    jar = Rusp::Testing.string_table
    Rusp::Testing.store_cookie(jar, "a=1; Path=/; HttpOnly")
    assert_equal "1", jar["a"]
    Rusp::Testing.store_cookie(jar, "a=; Path=/; Max-Age=0")
    assert_nil jar["a"]
  end

  def test_assertions_fail_with_messages
    e = assert_raises(Rusp::AssertionFailed) { assert_equal 1, 2 }
    assert_match "Expected: 1", e.message
    e2 = assert_raises(Rusp::AssertionFailed) { assert_includes [1, 2], 3 }
    assert_match "to include 3", e2.message
    assert_raises(Rusp::AssertionFailed) { assert_raises(ArgumentError) { 1 } }
    counter = [0]
    assert_difference(-> { counter[0] }, 2) { counter[0] += 2 }
    assert_raises(Rusp::AssertionFailed) { assert_no_difference(-> { counter[0] }) { counter[0] += 1 } }
    assert_in_delta 0.3, 0.1 + 0.2
  end
end
