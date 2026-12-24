# Facet::TOTP (lib/facet/auth/totp.rb) against RFC 4226 (HOTP) and
# RFC 6238 (TOTP, SHA-1) test vectors, Base32 (RFC 4648) and recovery codes.
class AuthTest < Facet::TestCase
  RFC_SECRET = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ" # "12345678901234567890"

  def test_base32_round_trip_and_rfc4648_vectors
    assert_equal "", Facet::TOTP.base32_encode("")
    assert_equal "MY", Facet::TOTP.base32_encode("f")
    assert_equal "MZXW6YTBOI", Facet::TOTP.base32_encode("foobar")
    assert_equal RFC_SECRET, Facet::TOTP.base32_encode("12345678901234567890")
    assert_equal "foobar", Facet::TOTP.base32_decode("mzxw 6ytb-oi======").to_s
    assert_nil Facet::TOTP.base32_decode("MZ1W")
    s = Facet::TOTP.random_secret
    assert_equal 32, s.length
    assert_equal 20, Facet::TOTP.base32_decode(s).to_s.bytesize
  end

  def test_hotp_rfc4226_vectors
    want = %w[755224 287082 359152 969429 338314 254676 287922 162583 399871 520489]
    want.each_with_index { |code, i| assert_equal code, Facet::TOTP.hotp(RFC_SECRET, i) }
  end

  def test_totp_rfc6238_sha1_vectors
    assert_equal "94287082", Facet::TOTP.hotp(RFC_SECRET, 59 / 30, 8)
    assert_equal "07081804", Facet::TOTP.hotp(RFC_SECRET, 1111111109 / 30, 8)
    assert_equal "14050471", Facet::TOTP.hotp(RFC_SECRET, 1111111111 / 30, 8)
    assert_equal "89005924", Facet::TOTP.hotp(RFC_SECRET, 1234567890 / 30, 8)
    assert_equal "69279037", Facet::TOTP.hotp(RFC_SECRET, 2000000000 / 30, 8)
    assert_equal "65353130", Facet::TOTP.hotp(RFC_SECRET, 20000000000 / 30, 8)
    assert_equal "005924", Facet::TOTP.at(RFC_SECRET, 1234567890)
  end

  def test_verify_window_and_replay
    t = 1234567890
    code = Facet::TOTP.at(RFC_SECRET, t)
    step = Facet::TOTP.verify(RFC_SECRET, code, at: t)
    assert_equal t / 30, step
    assert_equal t / 30, Facet::TOTP.verify(RFC_SECRET, code, at: t + 30)  # one step of drift
    assert_nil Facet::TOTP.verify(RFC_SECRET, code, at: t + 90)
    assert_nil Facet::TOTP.verify(RFC_SECRET, code, at: t, after: t / 30) # already used
    assert_nil Facet::TOTP.verify(RFC_SECRET, "12345", at: t)
    assert_nil Facet::TOTP.verify(RFC_SECRET, "abcdef", at: t)
    assert_equal t / 30, Facet::TOTP.verify(RFC_SECRET, code[0, 3].to_s + " " + code[3, 3].to_s, at: t)
  end

  def test_provisioning_uri
    uri = Facet::TOTP.provisioning_uri("ABC", "ada@example.com", issuer: "My Shop")
    assert_equal "otpauth://totp/My%20Shop:ada%40example.com?secret=ABC&issuer=My%20Shop&algorithm=SHA1&digits=6&period=30", uri
  end

  def test_recovery_codes_are_single_use
    codes = Facet::TOTP.recovery_codes
    assert_equal 10, codes.size
    assert_match(/\A[a-z2-9]{5}-[a-z2-9]{5}\z/, codes[0])
    stored = Facet::TOTP.digest_codes(codes)
    assert_equal 10, Facet::TOTP.remaining_codes(stored)
    rest = Facet::TOTP.use_recovery_code(stored, codes[3].upcase)
    refute_nil rest
    assert_equal 9, Facet::TOTP.remaining_codes(rest.to_s)
    assert_nil Facet::TOTP.use_recovery_code(rest.to_s, codes[3])
    refute_nil Facet::TOTP.use_recovery_code(rest.to_s, codes[4].delete("-"))
    assert_nil Facet::TOTP.use_recovery_code(stored, "nope")
  end
end
