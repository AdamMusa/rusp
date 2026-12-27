# Credentials, logging helpers, .env parsing and the test DSL's helpers.

# Credentials: the file format (AES-128-GCM over a Marshal-serialized
# String, base64(ciphertext)--base64(iv)--base64(tag)), checked against
# files another stack's encrypted-file writer produced; the format of
# earlier Rusp versions (AES-256-GCM, 64-character key); the YAML reader;
# per-environment files; the store's API.
class CredentialsTest < Rusp::TestCase
  # throwaway keys and the files they encrypt (test/fixtures/rails_credentials,
  # test/credentials_feature_test.rb says how they were made)
  KEY = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
  KEY16 = "c315c9871d277a9c8f923224894bd652"
  # written as a fresh file is: the contents a UTF-8 String (I"..." :E true)
  WRITTEN = "H2gTF6YPNaYUdYFCe3V9qZ81rMVpnd4tlj+zP+fRSMuErjlbq0vykZBumZmint4BpSAbQbdEa1DgutGrxCgwBCHNuIY4m1hDvs6A--9u6+eEaa8aG1VMg4--9l2GHZ7rYDxFZjv2vRcGjQ=="
  # saved after an edit: the editor's file read back as bytes ("...", no encoding)
  EDITED = "5wPpcmYsTOuKbx41ECViT0qNFfGLQKld9P3b4BPEqZpyPlM=--imHRi3MYLw/y18eM--4ThB1TrPCoia+KT+O9L8Rg=="

  def test_files_written_elsewhere_decrypt
    assert_equal "api_key: sk_live_production\naws:\n  access_key_id: AKIAPRODUCTION\n", Rusp::Credentials.decrypt(WRITTEN, KEY16)
    plain = Rusp::Credentials.decrypt(EDITED, KEY16)
    assert_equal "token: \u00e9t\u00e9\nnested:\n  deep: x\n", plain
    assert_equal "\u00e9t\u00e9", Rusp::Credentials.parse(plain)["token"]
    assert_equal "x", Rusp::Credentials.parse(plain)["nested.deep"]
  end

  def test_round_trip
    k = Rusp::Credentials.generate_key
    blob = Rusp::Credentials.encrypt("api_key: s3cret\n", k)
    assert_equal 3, blob.split("--").size
    assert_equal 12, Base64.strict_decode64(blob.split("--")[1].to_s).bytesize
    assert_equal "api_key: s3cret\n", Rusp::Credentials.decrypt(blob, k)
    refute_equal blob, Rusp::Credentials.encrypt("api_key: s3cret\n", k), "a fresh IV every time"
    long = "x: " + ("\u00e9" * 400) + "\n"
    assert_equal long, Rusp::Credentials.decrypt(Rusp::Credentials.encrypt(long, k), k)
    # the earlier format, under a 64-character key
    old = Rusp::Credentials.encrypt("api_key: s3cret\n", KEY)
    assert_equal "api_key: s3cret\n", Rusp::Credentials.decrypt(old, KEY)
  end

  def test_marshal_of_one_string
    assert_equal "\x04\x08I\"\x07hi\x06:\x06ET".b, Rusp::Credentials.marshal_string("hi")
    assert_equal "\x04\x08I\"\x00\x06:\x06ET".b, Rusp::Credentials.marshal_string("")
    assert_equal "\x7f".b, Rusp::Credentials.marshal_int(122)
    assert_equal "\x01\x7b".b, Rusp::Credentials.marshal_int(123)
    assert_equal "\x02\x2c\x01".b, Rusp::Credentials.marshal_int(300)
    assert_equal "\x03\x00\x00\x01".b, Rusp::Credentials.marshal_int(65536)
    [0, 1, 122, 123, 255, 256, 300, 65535, 65536, 70000].each do |n|
      s = "a" * n
      assert_equal s, Rusp::Credentials.unmarshal_string(Rusp::Credentials.marshal_string(s))
    end
    assert_equal "hi", Rusp::Credentials.unmarshal_string("\x04\x08\"\x07hi".b)          # binary
    assert_equal "hi", Rusp::Credentials.unmarshal_string("\x04\x08I\"\x07hi\x06:\x06EF".b) # US-ASCII
    assert_equal "hi", Rusp::Credentials.unmarshal_string("\x04\x08I\"\x07hi\x06:\x0dencoding\"\x0eShift_JIS".b)
    assert_raises(Rusp::CredentialsError) { Rusp::Credentials.unmarshal_string("\x04\x08i\x06".b) }
    assert_raises(Rusp::CredentialsError) { Rusp::Credentials.unmarshal_string("\x04\x08\"\x0ahi".b) }
  end

  def test_wrong_key_or_tampering_is_detected
    k = Rusp::Credentials.generate_key
    blob = Rusp::Credentials.encrypt("a: 1\n", k)
    e = assert_raises(Rusp::CredentialsError) { Rusp::Credentials.decrypt(blob, "f" * 32) }
    assert_match "Perhaps you passed the wrong key?", e.message
    assert_raises(Rusp::CredentialsError) { Rusp::Credentials.decrypt(WRITTEN, "f" * 32) }
    parts = blob.split("--")
    ct = Base64.strict_decode64(parts[0].to_s)
    ct.setbyte(0, ct.getbyte(0) ^ 1)
    forged = Base64.strict_encode64(ct) + "--" + parts[1].to_s + "--" + parts[2].to_s
    assert_raises(Rusp::CredentialsError) { Rusp::Credentials.decrypt(forged, k) }
    assert_raises(Rusp::CredentialsError) { Rusp::Credentials.decrypt("garbage", k) }
    e = assert_raises(Rusp::CredentialsError) { Rusp::Credentials.decrypt(blob, "short") }
    assert_equal "Encryption key must be exactly 32 characters.", e.message
  end

  def test_parse_flat_and_nested
    h = Rusp::Credentials.parse("# secrets\napi_key: abc\nquoted: \"x y\"\naws:\n  access_key_id: AK\n  secret: 'S # not a comment'\nafter: 1 # comment\n")
    assert_equal "abc", h["api_key"]
    assert_equal "x y", h["quoted"]
    assert_equal "AK", h["aws.access_key_id"]
    assert_equal "S # not a comment", h["aws.secret"]
    assert_equal "1", h["after"]
  end

  def test_parse_deeper_yaml
    h = Rusp::Credentials.parse("stripe:\n  keys:\n    publishable: pk\n  hook: wh\npem: |\n  -----BEGIN-----\n  two\n\nfold: >-\n  one\n  two\nhosts:\n- a\n- 'b'\nempty:\nnone: ~\nesc: \"a\\tb\\u00e9\"\nit: 'it''s'\n")
    assert_equal "pk", h["stripe.keys.publishable"]
    assert_equal "wh", h["stripe.hook"]
    assert_equal "-----BEGIN-----\ntwo\n", h["pem"]
    assert_equal "one two", h["fold"]
    assert_equal "a", h["hosts.0"]
    assert_equal "b", h["hosts.1"]
    assert_nil h["empty"]
    assert_nil h["none"]
    assert_equal "a\tb\u00e9", h["esc"]
    assert_equal "it's", h["it"]
    assert_raises(Rusp::CredentialsError) { Rusp::Credentials.parse("just text\n") }
  end

  def test_the_store
    s = Rusp::Credentials.load("api_key: k\naws:\n  id: AK\n  blank: ''\nstripe:\n  keys:\n    pub: pk\nnothing:\n")
    assert_equal "k", s[:api_key]
    assert_equal "k", s["api_key"]
    assert_equal "AK", s[:aws][:id], "a nested mapping indexes like a Hash"
    assert_equal "pk", s[:stripe][:keys][:pub]
    assert_equal "AK", s.dig(:aws, :id)
    assert_equal "pk", s.dig(:stripe, :keys, :pub)
    assert_equal "AK", s.section(:aws)[:id]
    assert_equal "AK", s[:aws].fetch(:id)
    assert_equal ["api_key", "aws", "stripe", "nothing"], s.keys, "Strings without a symbol table"
    assert s.key?(:aws)
    assert s.key?(:nothing), "a key with no value is there, nil"
    assert_nil s.fetch(:nothing)
    refute s.key?(:nope)
    assert_equal "d", s.fetch(:nope, "d")
    e = assert_raises(KeyError) { s.fetch(:nope) }
    assert_equal "key not found: :nope", e.message
    assert_equal "AK", s.section(:aws).value!("id")
    e = assert_raises(KeyError) { s.section(:aws).value!("blank") }
    assert_equal ":blank is blank", e.message
    assert_raises(KeyError) { s.section!("nope") }
    assert_raises(KeyError) { s.value!("nothing") }
    assert s.value?("api_key")
    refute s.section(:aws).value?("blank")
    assert_equal "k", s.string_at!("api_key")
  end

  def test_values_are_typed
    s = Rusp::Credentials.load("port: 5432\nhex: 0x1F\noct: 0755\nbig: 1_000\nratio: 1.5\nsci: 1.0e+3\ninf: .inf\n" \
                               "up: true\ndown: no\nnone: ~\nmode: :fast\nzip: 08\nver: 1.2.3\nquoted: \"5432\"\n" \
                               "hosts:\n  - a\n  - 2\n  - name: db\n    port: 5\nflow: [1, x]\nfm: {a: 1}\n")
    assert_equal 5432, s[:port]
    assert_equal 31, s[:hex]
    assert_equal 493, s[:oct]
    assert_equal 1000, s[:big]
    assert_equal 1.5, s[:ratio]
    assert_equal 1000.0, s[:sci]
    assert s[:inf] > 1.0e308
    assert_equal true, s[:up]
    assert_equal false, s[:down]
    assert_nil s[:none]
    assert_equal "08", s[:zip]
    assert_equal "1.2.3", s[:ver]
    assert_equal "5432", s[:quoted]
    assert_equal "fast", s[:mode], "a String without a symbol table"
    assert_equal 3, s[:hosts].size
    assert_equal "a", s[:hosts][0]
    assert_equal 2, s[:hosts][1]
    assert_equal "db", s[:hosts][2][:name]
    assert_equal 5, s.dig(:hosts, 2, :port)
    assert_equal 1, s[:flow][0]
    assert_equal 1, s[:fm][:a]
    assert_equal 5432, s.integer_at("port")
    assert_nil s.integer_at("ratio")
    assert_equal 1.5, s.float_at("ratio")
    assert s.bool_at("up")
    refute s.bool_at("down")
    assert_equal "1.2.3", s.string_at("ver")
    assert_equal "5432", Rusp::Credentials.parse("port: 5432\n")["port"], "the commands print the text"
    Rusp::Credentials.symbols({ "port" => :port, "mode" => :mode, "fast" => :fast, "fm" => :fm, "a" => :a })
    assert_equal :fast, Rusp::Credentials.load("mode: :fast\n")[:mode]
    assert_equal [:port, :mode], Rusp::Credentials.load("port: 1\nmode: :fast\n").keys
    assert_equal 1, Rusp::Credentials.load("fm: {a: 1}\n").to_h[:fm][:a]
  end

  def test_the_environment_file_wins
    ENV["RUSP_MASTER_KEY"] = KEY16
    ENV["RUSP_ENV"] = "test"
    Rusp::Credentials.embed(Rusp::Credentials.encrypt("api_key: k1\nsmtp:\n  password: pw\n", KEY16))
    assert_equal "k1", Rusp.credentials[:api_key]
    assert_equal "pw", Rusp.credentials.dig(:smtp, :password)
    assert_nil Rusp.credentials[:missing]
    assert_raises(KeyError) { Rusp.credentials.fetch(:missing) }
    Rusp::Credentials.embed_env("production", WRITTEN)
    assert_equal "k1", Rusp.credentials[:api_key], "test reads the main file"
    ENV["RUSP_ENV"] = "production" # (as a production boot, which reads the files once)
    Rusp::Credentials.embed_env("production", WRITTEN)
    assert_equal "sk_live_production", Rusp.credentials[:api_key], "production reads its own file, and only it"
    assert_nil Rusp.credentials.dig(:smtp, :password)
    assert_equal "config/credentials/production.yml.enc", Rusp::Credentials.current_file[0]
    ENV["RUSP_MASTER_KEY"] = "f" * 32
    Rusp::Credentials.embed_env("production", WRITTEN)
    e = assert_raises(Rusp::CredentialsError) { Rusp.credentials }
    assert_equal "Couldn't decrypt config/credentials/production.yml.enc. Perhaps you passed the wrong key?", e.message
    ENV["RUSP_MASTER_KEY"] = ""
    ENV["RUSP_MASTER_KEY_FILE"] = "no/such.key"
    Rusp::Credentials.embed_env("production", WRITTEN)
    assert_nil Rusp.credentials[:api_key], "no key: no credentials"
    ENV["RUSP_REQUIRE_MASTER_KEY"] = "1"
    Rusp::Credentials.embed_env("production", WRITTEN)
    e = assert_raises(Rusp::CredentialsError) { Rusp.credentials }
    assert_match "Missing encryption key to decrypt file with.", e.message
    assert_match "no/such.key", e.message
  ensure
    ENV["RUSP_REQUIRE_MASTER_KEY"] = ""
    ENV["RUSP_MASTER_KEY_FILE"] = ""
    ENV["RUSP_MASTER_KEY"] = ""
    ENV["RUSP_ENV"] = "test"
    Rusp::Credentials.embed_env("production", "")
    Rusp::Credentials.embed("")
  end

  def test_generated_keys
    k = Rusp::Credentials.generate_key
    assert_match(/\A[0-9a-f]{32}\z/, k)
    refute_equal k, Rusp::Credentials.generate_key
    assert_match(/\A[0-9a-f]{128}\z/, Rusp::Credentials.generate_secret)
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
