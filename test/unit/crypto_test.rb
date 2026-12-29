# Rusp's own JSON, Base64, digests, random bytes, AES-GCM, HMAC/HKDF,
# X25519, P-256 ECDH, the TLS 1.2 PRF and signature verification (lib/rusp/{json,base64,digest,
# secure_random,crypto,x25519,x509}.rb), against the published test
# vectors (RFC 4648, FIPS 180-4 / RFC 1321, RFC 4231, RFC 5869, the GCM
# spec, RFC 7748) and signatures made by OpenSSL.
class CryptoTest < Rusp::TestCase
  EC256_SPKI = "3059301306072a8648ce3d020106082a8648ce3d0301070342000460096b5e1b07bec82b6853f4799cb982f50e2fd66724b7b40912c97fdba3cc824ebe3c2079a0134e3f7911a116362528039ee7f48138abeea6f9b7906f298ea3"
  EC256_SIG = "304502201a496dec9c09965cff5371000c3bdcdbcd20b9d2ef6643bdba9050c0ef7ed9b8022100c0f3a5a3c55bc6285eca1a8435a6e1dfa5193a3e4a90d8fd29eed20528492efb"
  EC384_SPKI = "3076301006072a8648ce3d020106052b81040022036200048fad82dd99f18cdd66d2ae60ccfb3d150cfa55dfea8780f4c4e62028083acc9b8c0f25dbc65285d9d7ecd04a24df86dc0896bbed1b1add23932c9b74bc235b281640dcc11b9d467ee6f6356abe296480c37659b5d4728cc4d71c320077e5586c"
  EC384_SIG = "306502301abc7998d966ae159fbdb8affa41e9cadb8f8b1c5a567e7b1a761a9c05a6d9a9bf163cf2b02d3159aff36d323568d5f8023100f82c55c03bde967d38e0dc87ef03c991d984243ae326ce380b6d47fff07a37270817c11f669b4ae61b90b0bfcd4be015"
  RSA_SPKI = "30820122300d06092a864886f70d01010105000382010f003082010a0282010100a31251253be3faf0d91705ea006ea622942207ad9d10eba3caf9f08c46aa3ceaec0641e98e9bb9140c0200efe636bf3a684534e49ecc3df73958e0b0a1ac0845ba117cb2a3dfd1553ed0653e4a82ddd4c02ac8b558ea704357db3b6394344f33f7fe07a6a2b43056401c8651497a1f677ffc438e727ce2ad74f929ca5e3b498f1900dfca426c8f9267a7e7603ff45cb13b17cb93af56af74a1c972724a62da074adbd8c251ad03ad036fba9358173402ef325d7a0aedeeec70e8c2e31a368c37567a9da0553d175939da668ae7d38ad207d15f247067da8f3563e0b560cf83d49b641cc6c996e9368482310f4cc1ef594708eee7df479286dfada3262604bcf10203010001"
  RSA_PKCS1_SIG = "89b006728fa9789658a4b7b2adda484c1bd6e7c89557436f58fbe9bcc5b3e85f4007b0064cdf5c662039f4d2a4caf8a59f8ef0fb691de112dd81ddf64e36c31d3eee56b47c541a410da5fa8b1b1e1c9ebf6e29d0146a0171533e684500f9672ad3c468e8f273c422aae3891c55a5596822f9191e08457f85d816d8a51b107b50ef329a2c9ffed327407efca9e31b2bae08146ff4d5214531f3d86f3cf21ca0089ce48d8c625fde165ae2e8dc86ab9fbcdd26639b33a2b50afde18e93abce6ad7ba301174f21ac3c8b74a6e39bd06fc5b083fa8f0622254bbb5646509909ded14d7c8af6f39995f30427b1c62accea8c4b4ed638ce8a521d8f87e8bcd32e1f8fe"
  RSA_PSS_SIG = "0bc94aea0f19d427e7fea51bd6484bad2f389fa7cdc917c88e2af9e7e485ead7b82929814c493a12711d9c779b451f6bf9cfcdbd6f02fd10b15d1a9ed8f72767a2575058e5a33c2e35210a3b0b8ba690ad24576091dd483c87aac784b8a6bd9a5349559fa0e305348d1600ff9b5072d4804a96c1524353a220aad7ec210b8b6f33fa95c8ccbc25be77bea9d39caf35f4d468bd41ed1718e7c9c222aa2cc28533ecfc5e126f1d6050376a6af6624f10360089bf0f374f3e6732604421dc26501be23b9ed92addda6b3ab859d59d2dfc1cb84aac3a4f179cde9f1cca22fa7e3f4a5bf531215f79600d139bb30feba90a7da14e03e2064b2fd696f7b500dc12a0b4"

  def hx(s)
    [s].pack("H*").b
  end

  def test_json_parse_values
    v = JSON.parse('{"a":[1,-2.5,"x",true,false,null],"b":{"c":"d"},"e":1e3,"big":12345678901234567890}')
    assert_equal [1, -2.5, "x", true, false, nil], v["a"]
    assert_equal({ "c" => "d" }, v["b"])
    assert_equal 1000.0, v["e"]
    assert_equal "12345678901234567890", v["big"].to_s
    assert_equal 9_223_372_036_854_775_807, JSON.parse("9223372036854775807")
    assert_equal(-9_223_372_036_854_775_808, JSON.parse("-9223372036854775808"))
    assert_equal 42, JSON.parse(" 42 ")
    assert_equal "s", JSON.parse('"s"')
    assert_nil JSON.parse("null")
    assert_equal [], JSON.parse("[ ]")
    assert_equal [1, 2], JSON.parse("/* a */ [1, // b\n 2]")
  end

  def test_json_string_escapes_and_surrogates
    assert_equal "q\"b\\s/\b\f\n\r\t", JSON.parse('"q\\"b\\\\s\\/\\b\\f\\n\\r\\t"')
    assert_equal "é", JSON.parse('"\\u00e9"')
    assert_equal "😀", JSON.parse('"\\ud83d\\ude00"')
    assert_equal "€ ok", JSON.parse('"\\u20AC ok"')
    assert_equal Encoding::UTF_8, JSON.parse('"x"').encoding
  end

  def test_json_parse_errors
    ['', '[1,]', '{"a":1,}', '01', 'nul', '"\\x"', "\"a\nb\"", '[1 2]', '{"a" 1}', 'NaN', '"\\ud800"',
     '"abc', '[', '{"a":1}x', '1.', '.5', '-', '{1:2}', "\"\\ud800\\u0041\""].each do |bad|
      raised = false
      begin
        JSON.parse(bad)
      rescue JSON::ParserError
        raised = true
      end
      assert raised, "#{bad.inspect} must not parse"
    end
    raised = false
    begin
      JSON.parse("[" * 101 + "]" * 101)
    rescue JSON::NestingError
      raised = true
    end
    assert raised, "nesting past 100 is refused"
    assert_equal 1, JSON.parse("[" * 100 + "]" * 100).size
  end

  def test_json_generate
    assert_equal '{"a":[1,null,true,false,"x"],"b":{"c":1.5}}',
                 JSON.generate({ "a" => [1, nil, true, false, "x"], "b" => { "c" => 1.5 } })
    assert_equal '{"sym":"val","3":2}', JSON.generate({ sym: :val, 3 => 2 })
    assert_equal '"q\\"\\\\\\n\\u0001é"', JSON.generate("q\"\\\n\u0001é")
    assert_equal "12345678901234567890", JSON.generate(12_345_678_901_234_567_890)
    assert_equal "1.0e+20", JSON.generate(1.0e20)
    assert_equal "[]", JSON.generate([])
    assert_equal "{\n  \"a\": [\n    1\n  ],\n  \"b\": {}\n}", JSON.pretty_generate({ "a" => [1], "b" => {} })
    nan = false
    begin
      JSON.generate([0.0 / 0.0])
    rescue JSON::GeneratorError
      nan = true
    end
    assert nan, "NaN is not JSON"
    bad = false
    begin
      JSON.generate(["\xff".b])
    rescue JSON::GeneratorError
      bad = true
    end
    assert bad, "invalid UTF-8 is refused"
    src = '{"k":[1,2,{"x":"y"}],"s":"t\\u00e9"}'
    assert_equal JSON.generate(JSON.parse(src)), JSON.generate(JSON.parse(JSON.generate(JSON.parse(src))))
  end

  # A long String with every kind of escape, so the output is sized by
  # counting them (and grown once) rather than for the worst case.
  def test_json_generate_long_strings_with_every_escape
    unit = "q\"b\\n\nr\rt\tb\bf\fc\u0001<p>&amp;\u2028\u2029\u2713\u00e9 "
    want = "q\\\"b\\\\n\\nr\\rt\\tb\\bf\\fc\\u0001\\u003cp\\u003e\\u0026amp;\\u2028\\u2029\u2713\u00e9 "
    [1, 3, 40, 400].each do |n|
      assert_equal "\"" + want * n + "\"", JSON.generate(unit * n)
      assert_equal "{\"k\":\"" + want * n + "\",\"n\":1}", JSON.generate({ "k" => unit * n, "n" => 1 })
    end
    plain = "x" * 5000
    assert_equal "\"" + plain + "\"", JSON.generate(plain)
  end

  def test_base64_rfc4648_vectors
    { "" => "", "f" => "Zg==", "fo" => "Zm8=", "foo" => "Zm9v", "foob" => "Zm9vYg==", "fooba" => "Zm9vYmE=",
      "foobar" => "Zm9vYmFy" }.each do |plain, enc|
      assert_equal enc, Base64.strict_encode64(plain)
      assert_equal plain, Base64.strict_decode64(enc)
      assert_equal enc.delete("="), Base64.urlsafe_encode64(plain, padding: false)
      assert_equal plain, Base64.urlsafe_decode64(enc.delete("="))
    end
    assert_equal "-_79", Base64.urlsafe_encode64("\xfb\xfe\xfd".b)
    assert_equal "+/79", Base64.strict_encode64("\xfb\xfe\xfd".b)
    assert_equal "hello", Base64.decode64("aGVs\nbG8=")
    ["a", "Zm9vYg=", "Zm9v*", "Zm9=", "Zm9vYh=="].each do |bad|
      raised = false
      begin
        Base64.strict_decode64(bad)
      rescue ArgumentError
        raised = true
      end
      assert raised, "#{bad} is not strict Base64"
    end
  end

  # The C coder (lib/rusp/crypto/base64.rb) against what the Ruby one and
  # the base64 gem answer, edge cases included.
  def test_base64_edges_match_the_gem
    all = (0..255).map(&:chr).join.b
    enc = Base64.strict_encode64(all)
    assert_equal 344, enc.bytesize
    assert enc.start_with?("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4vMDEyMzQ1Njc4OTo7PD0+P0BB")
    assert_equal all, Base64.strict_decode64(enc)
    u = Base64.urlsafe_encode64(all, padding: false)
    assert_equal enc.tr("+/", "-_").delete("="), u
    assert_equal all, Base64.urlsafe_decode64(u)
    assert_equal "\xfb\xfe\xfd".b, Base64.urlsafe_decode64("+/79") # the gem takes "+/" too
    assert_equal "f", Base64.urlsafe_decode64("Zg==")
    assert_equal "f", Base64.urlsafe_decode64("Zg")
    assert_equal "Zg==", Base64.urlsafe_encode64("f")
    ["Zg=", "Zh", "Zm9v*mFy", "Z", "Zg==="].each do |bad|
      raised = false
      begin
        Base64.urlsafe_decode64(bad)
      rescue ArgumentError
        raised = true
      end
      assert raised, "#{bad} is not URL-safe Base64"
    end
    ["Zh==", "Zm9vYg", "Zm9vYmE", "-_79"].each do |bad| # trailing bits, missing padding, URL alphabet
      raised = false
      begin
        Base64.strict_decode64(bad)
      rescue ArgumentError
        raised = true
      end
      assert raised, "#{bad} is not strict Base64"
    end
    assert_equal "foobar", Base64.decode64("Zm9v YmFy")
    assert_equal "foob", Base64.decode64("Zm9vYg")
    assert_equal "foo", Base64.decode64("Zm9v=YmFy")
    assert_equal "", Base64.decode64("")
    assert_equal "Zm9vYmFy\n", Base64.encode64("foobar")
    assert_equal 2, Base64.encode64("x" * 50).count("\n")
    big = ("\x01\xfe" * 70_000).b
    assert_equal big, Base64.strict_decode64(Base64.strict_encode64(big))
    assert_equal "Zm9v", Base64.strict_encode64("foo") # a small one after a big one
    assert_equal "", Base64.strict_encode64("")
    assert_equal "", Base64.strict_decode64("")
  end

  def test_digests_match_the_standard_vectors
    abc = "abc"
    long = "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
    assert_equal "a9993e364706816aba3e25717850c26c9cd0d89d", Digest::SHA1.hexdigest(abc)
    assert_equal "84983e441c3bd26ebaae4aa1f95129e5e54670f1", Digest::SHA1.hexdigest(long)
    assert_equal "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", Digest::SHA256.hexdigest(abc)
    assert_equal "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1", Digest::SHA256.hexdigest(long)
    assert_equal "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", Digest::SHA256.hexdigest("")
    assert_equal "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0", Digest::SHA256.hexdigest("a" * 1_000_000)
    assert_equal "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7",
                 Digest::SHA384.hexdigest(abc)
    assert_equal "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f",
                 Digest::SHA512.hexdigest(abc)
    assert_equal "900150983cd24fb0d6963f7d28e17f72", Digest::MD5.hexdigest(abc)
    assert_equal "d41d8cd98f00b204e9800998ecf8427e", Digest::MD5.hexdigest("")
    assert_equal 32, Digest::SHA256.digest(abc).bytesize
    assert_equal "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", Digest::SHA1.base64digest("dGhlIHNhbXBsZSBub25jZQ==258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
  end

  # CRuby's digest API (lib/rusp/stdlib/digest.rb): instances hashed in
  # pieces across block boundaries, each dup with its own state, SHA2, the
  # class tree a gem's code checks.
  def test_digest_instances_match_the_one_shot_digests
    msg = "The quick brown fox jumps over the lazy dog, " * 7
    [Digest::SHA1, Digest::SHA256, Digest::SHA384, Digest::SHA512, Digest::MD5].each do |k|
      d = k.new
      i = 0
      [1, 63, 2, 130, 7, 1000].each do |n|
        d << msg.byteslice(i, n).to_s
        i += n
      end
      assert_equal k.hexdigest(msg), d.hexdigest
      assert_equal k.digest(msg), d.digest
      assert_equal k.hexdigest(""), k.new.hexdigest
    end
    d = Digest::SHA256.new.update("ab")
    e = d.dup
    e.update("c")
    assert_equal Digest::SHA256.hexdigest("ab"), d.hexdigest
    assert_equal Digest::SHA256.hexdigest("abc"), e.hexdigest
    assert_equal Digest::SHA256.hexdigest("abc"), d.reset.update("abc").to_s
    assert_equal Digest::SHA256.digest("xyz"), Digest::SHA256.new.digest("xyz")
    assert_equal 48, Digest::SHA384.new.digest_length
    assert_equal 128, Digest::SHA512.new.block_length
    assert_equal Digest::SHA512.hexdigest("abc"), Digest::SHA2.new(512).hexdigest("abc")
    assert_equal Digest::SHA256.hexdigest("abc"), Digest::SHA2.new.update("a").update("bc").hexdigest
    assert Digest::SHA256.new.is_a?(Digest::Base)
    assert Digest::MD5.new.is_a?(Digest::Instance)
    assert_equal "01ff", Digest.hexencode("\x01\xff".b)
  end

  # securerandom's names a gem calls (lib/rusp/stdlib/securerandom.rb).
  def test_securerandom_as_gems_call_it
    assert_match(/\A\h{8}-\h{4}-7\h{3}-[89ab]\h{3}-\h{12}\z/, SecureRandom.uuid_v7)
    assert_equal 5, SecureRandom.bytes(5).bytesize
  end

  def test_hmac_and_hkdf_vectors
    # RFC 4231 test case 2
    assert_equal "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
                 Rusp::Crypto.hmac(2, "Jefe", "what do ya want for nothing?").unpack1("H*")
    assert_equal "af45d2e376484031617f78d2b58a6b1b9c7ef464f5a01b47e42ec3736322445e8e2240ca5e69e2c78b3239ecfab21649",
                 Rusp::Crypto.hmac(3, "Jefe", "what do ya want for nothing?").unpack1("H*")
    # RFC 4231 test case 6: a key longer than the block
    assert_equal "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54",
                 Rusp::Crypto.hmac(2, ("\xaa" * 131).b, "Test Using Larger Than Block-Size Key - Hash Key First").unpack1("H*")
    # RFC 2202 (SHA-1) and RFC 4231 (SHA-512), and the empty key and message
    assert_equal "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79", Rusp::Digest.hmac(1, "Jefe", "what do ya want for nothing?").unpack1("H*")
    assert_equal "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea2505549758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737",
                 Rusp::Crypto.hmac(4, "Jefe", "what do ya want for nothing?").unpack1("H*")
    assert_equal "80b24263c7c1a3ebb71493c1dd7be8b49b46d1f41b4aeec1121b013783f8f3526b56d037e05f2598bd0fd2215d6a1e5295e64f73f63f0aec8b915a985d786598",
                 Rusp::Crypto.hmac(4, ("\xaa" * 131).b, "Test Using Larger Than Block-Size Key - Hash Key First").unpack1("H*")
    assert_equal "b613679a0814d9ec772f95d778c35fc5ff1697c493715653c6c712144292c5ad", Rusp.hmac_sha256_hex("", "")
    assert_equal "b8fcb99878dc66137514ad6c27c2f5207b66488dc40b7d5b0b5aa7d7c934ff8c",
                 Rusp.hmac_sha256_hex("facet-secret" + "turbo", "Z2lkOi8vYXBwL05vdGUvMQ")
    assert Rusp.secure_compare("abc", "abc")
    refute Rusp.secure_compare("abc", "abd")
    refute Rusp.secure_compare("abc", "ab")
    # RFC 5869 test case 1
    okm = Rusp::Crypto.hkdf(("\x0b" * 22).b, hx("000102030405060708090a0b0c"), hx("f0f1f2f3f4f5f6f7f8f9"), 42)
    assert_equal "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865", okm.unpack1("H*")
  end

  def test_aes_gcm_vectors
    # GCM spec test cases 2 (AES-128) and 14 (AES-256): zero key, IV and block
    c128 = Rusp::Crypto.seal(("\0" * 16).b, ("\0" * 12).b, "", ("\0" * 16).b)
    assert_equal "0388dace60b6a392f328c2b971b2fe78ab6e47d42cec13bdf53a67b21257bddf", c128.unpack1("H*")
    c256 = Rusp::Crypto.seal(("\0" * 32).b, ("\0" * 12).b, "", ("\0" * 16).b)
    assert_equal "cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919", c256.unpack1("H*")
    assert_equal ("\0" * 16).b, Rusp::Crypto.open(("\0" * 16).b, ("\0" * 12).b, "", c128)
    bad = c128.dup
    bad.setbyte(0, bad.getbyte(0) ^ 1)
    assert_nil Rusp::Crypto.open(("\0" * 16).b, ("\0" * 12).b, "", bad)
  end

  def test_secure_random
    assert_equal 16, SecureRandom.random_bytes(16).bytesize
    assert_match(/\A[0-9a-f]{24}\z/, SecureRandom.hex(12))
    assert_match(/\A[A-Za-z0-9_-]{43}\z/, SecureRandom.urlsafe_base64(32))
    assert_match(/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/, SecureRandom.uuid)
    assert_match(/\A[A-Za-z0-9]{20}\z/, SecureRandom.alphanumeric(20))
    refute_equal SecureRandom.hex(16), SecureRandom.hex(16)
    100.times { n = SecureRandom.random_number(7); assert n >= 0 && n < 7 }
  end

  def test_x25519_rfc7748_vectors
    x = Rusp::X25519
    assert_equal "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552",
                 x.scalarmult(hx("a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4"),
                              hx("e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c")).unpack1("H*")
    a = hx("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
    b = hx("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
    assert_equal "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a", x.public_key(a).unpack1("H*")
    assert_equal "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f", x.public_key(b).unpack1("H*")
    assert_equal "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742", x.shared(a, x.public_key(b)).to_s.unpack1("H*")
    assert_nil x.shared(a, ("\0" * 32).b)
  end

  # RFC 5903 8.1 (ECDH over P-256), plus the edges of the scalar range
  # and points that must be refused.
  def test_p256_rfc5903_vectors
    p = Rusp::P256
    i = hx("c88f01f510d9ac3f70a292daa2316de544e9aab8afe84049c62a9c57862d1433")
    r = hx("c6ef9c5d78ae012a011164acb397ce2088685d8f06bf9be0b283ab46476bee53")
    gi = "04dad0b65394221cf9b051e1feca5787d098dfe637fc90b9ef945d0c37725811805271a0461cdb8252d61f1c456fa3e59ab1f45b33accf5f58389e0577b8990bb3"
    gr = "04d12dfb5289c8d4f81208b70270398c342296970a0bccb74c736fc7554494bf6356fbf3ca366cc23e8157854c13c58d6aac23f046ada30f8353e74f33039872ab"
    assert_equal gi, p.public_key(i).to_s.unpack1("H*")
    assert_equal gr, p.public_key(r).to_s.unpack1("H*")
    shared = "d6840f6b42f6edafd13116e0e12565202fef8e9ece7dce03812464d04b9442de"
    assert_equal shared, p.shared(i, hx(gr)).to_s.unpack1("H*")
    assert_equal shared, p.shared(r, hx(gi)).to_s.unpack1("H*")
    # n - 1 gives -G; 0 and n are not private keys
    nm1 = hx("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550")
    assert_equal "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296b01cbd1c01e58065711814b583f061e9d431cca994cea1313449bf97c840ae0a",
                 p.public_key(nm1).to_s.unpack1("H*")
    assert_nil p.public_key(("\0" * 32).b)
    assert_nil p.public_key(hx("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551"))
    # off the curve, compressed, wrong length, coordinates not below p
    bad = hx(gr)
    bad.setbyte(64, bad.getbyte(64) ^ 1)
    assert_nil p.shared(i, bad)
    assert_nil p.shared(i, hx("02" + gr[2, 64]))
    assert_nil p.shared(i, hx(gr[0, 128]))
    assert_nil p.shared(i, hx("04" + "ff" * 64))
    kp = p.keypair
    assert_equal 32, kp[0].bytesize
    assert_equal kp[1], p.public_key(kp[0])
    other = p.keypair
    assert_equal p.shared(kp[0], other[1]), p.shared(other[0], kp[1])
  end

  # The TLS 1.2 PRF (P_SHA256), against the widely used test vector
  # (www.ietf.org/mail-archive/web/tls/current/msg03416.html).
  def test_tls12_prf_sha256
    out = Rusp::TLS.prf(2, hx("9bbe436ba940f017b17652849a71db35"), "test label", hx("a0ba9f936cda311827a6f796ffd5198c"), 100)
    assert_equal "e3f229ba727be17b8d122620557cd453c2aab21d07c3d495329b52d4e61edb5a6b301791e90d35c9c9a46b4e14baf9af0fa022f7077def17abfd3797c0564bab4fbc91666e9def9b97fce34f796789baa48082d122ee42c5a72e5a5110fff70187347b66",
                 out.unpack1("H*")
  end

  def test_signatures_made_by_openssl_verify
    v = Rusp::X509
    msg = "facet signature test"
    ec = v.public_key(v.der(hx(EC256_SPKI)))
    assert v.verify(ec, v::ECDSA, v::SHA256, msg, hx(EC256_SIG))
    refute v.verify(ec, v::ECDSA, v::SHA256, msg + "!", hx(EC256_SIG))
    ec384 = v.public_key(v.der(hx(EC384_SPKI)))
    assert v.verify(ec384, v::ECDSA, v::SHA384, msg, hx(EC384_SIG))
    refute v.verify(ec384, v::ECDSA, v::SHA384, msg, hx(EC256_SIG))
    rsa = v.public_key(v.der(hx(RSA_SPKI)))
    assert v.verify(rsa, v::RSA_PKCS1, v::SHA256, msg, hx(RSA_PKCS1_SIG))
    refute v.verify(rsa, v::RSA_PKCS1, v::SHA384, msg, hx(RSA_PKCS1_SIG))
    assert v.verify(rsa, v::RSA_PSS, v::SHA384, msg, hx(RSA_PSS_SIG))
    tampered = hx(RSA_PSS_SIG)
    tampered.setbyte(10, tampered.getbyte(10) ^ 0x40)
    refute v.verify(rsa, v::RSA_PSS, v::SHA384, msg, tampered)
    refute v.verify(rsa, v::RSA_PKCS1, v::SHA256, msg, hx(RSA_PSS_SIG))
  end

  # A credentials file written by the OpenSSL-based Rusp (the
  # layout ciphertext--iv--tag), AES-256-GCM. It still opens, and what
  # Rusp writes now opens with OpenSSL's layout too.
  def test_credentials_written_by_openssl_still_decrypt
    key = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
    blob = "cWgypXrMgsi3J8S0MgsZpc6GkZTKd0GmKsXnufozHPecFH9PfcNXSSXmB6t790IW--xKLfEQHdmhVjXrP7--hscwL8cs2FpDojae/eDXpg=="
    plain = Rusp::Credentials.decrypt(blob, key)
    assert_equal "api_key: sk_live_123\naws:\n  access_key_id: AKIA\n", plain
    assert_equal "AKIA", Rusp::Credentials.parse(plain)["aws.access_key_id"]
    again = Rusp::Credentials.encrypt(plain, key)
    assert_equal 3, again.split("--").size
    assert_equal plain, Rusp::Credentials.decrypt(again, key)
    wrong = false
    begin
      Rusp::Credentials.decrypt(blob, "ff" * 32)
    rescue Rusp::CredentialsError
      wrong = true
    end
    assert wrong, "a wrong key is refused"
  end

  def test_hostname_matching
    v = Rusp::X509
    assert v.name_matches?("*.example.com", "a.example.com")
    refute v.name_matches?("*.example.com", "a.b.example.com")
    refute v.name_matches?("*.example.com", "example.com")
    refute v.name_matches?("*.com", "example.com")
    assert v.name_matches?("Example.COM", "example.com.")
    assert_equal [127, 0, 0, 1], v.ip_bytes("127.0.0.1").to_s.bytes
    assert_equal 16, v.ip_bytes("::1").to_s.bytesize
    assert_nil v.ip_bytes("example.com")
    assert v.dns_within?("a.example.com", "example.com")
    refute v.dns_within?("badexample.com", "example.com")
  end
end
