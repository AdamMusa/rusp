# Rusp::RailsCompat against reference tokens: PBKDF2-HMAC-SHA256
# (RFC 7914's vector), and a signed id, a signed cookie, a signed Turbo
# stream name and a signed GlobalID made by the reference implementation
# of these formats (version 8.1) under SECRET_KEY_BASE = "0123456789abcdef" * 8.
class RailsCompatTest < Rusp::TestCase
  SECRET = "0123456789abcdef" * 8
  SID = "eyJfcmFpbHMiOnsiZGF0YSI6NDIsInB1ciI6InVzZXIvYXZhdGFyIn19--d88a50dc8ac4631883ed5771a9a1be61de599f7ebf36114b3e806ea4c54cfcb8"
  COOKIE = "eyJfcmFpbHMiOnsibWVzc2FnZSI6IkluUnZhekV5TXlJPSIsImV4cCI6IjIwOTktMDEtMDFUMDA6MDA6MDAuMDAwWiIsInB1ciI6ImNvb2tpZS5zZXNzaW9uX3Rva2VuIn19--cb6ca72b42f97aba95459c548c2cc9320e04db99"
  STREAM = "InJvb21zIg==--9c54584bdecc68fb9832120bbc8dee2525334759d93c48d3013e64166894e135"
  SGID = "eyJfcmFpbHMiOnsiZGF0YSI6ImdpZDovL2NhbXBmaXJlL1VzZXIvNyIsInB1ciI6ImF0dGFjaGFibGUifX0=--5d9456d5229b0e10db8442275feab5ccbab3be30"

  def setup
    ENV["SECRET_KEY_BASE"] = SECRET
    Rusp::RailsCompat.enable!("campfire")
  end

  def teardown
    Rusp::RailsCompat.enable!("")
    ENV.delete("SECRET_KEY_BASE")
  end

  def test_pbkdf2_sha256_two_blocks
    dk = Rusp::RailsCompat.pbkdf2_sha256("passwd", "salt", 1, 64)
    assert_equal "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783", Digest.hex(dk)
  end

  def test_signed_id_matches_rails
    assert_equal SID, Rusp::RailsCompat.signed_id("User", 42, "avatar", 0)
    assert_equal 42, Rusp::RailsCompat.verify_signed_id("User", SID, "avatar")
    assert_nil Rusp::RailsCompat.verify_signed_id("User", SID, "transfer")
    assert_nil Rusp::RailsCompat.verify_signed_id("User", SID.sub("--d8", "--d9"), "avatar")
  end

  def test_signed_cookie_verifies_and_round_trips
    assert_equal "tok123", Rusp::RailsCompat.verify_cookie("session_token", COOKIE)
    assert_nil Rusp::RailsCompat.verify_cookie("other", COOKIE)
    made = Rusp::RailsCompat.sign_cookie("session_token", "abc", 3600)
    assert_equal "abc", Rusp::RailsCompat.verify_cookie("session_token", made)
    expired = Rusp::RailsCompat.sign_cookie("session_token", "abc", -10)
    assert_equal "abc", Rusp::RailsCompat.verify_cookie("session_token", Rusp::RailsCompat.sign_cookie("session_token", "abc", 0))
    assert_nil Rusp::RailsCompat.verify_cookie("session_token", expired.sub("--", "-x-")) # tampered
  end

  def test_stream_names_and_global_ids
    assert_equal STREAM, Rusp::RailsCompat.sign_stream("rooms")
    assert_equal "rooms", Rusp::RailsCompat.verify_stream(STREAM)
    assert_equal SGID, Rusp::RailsCompat.sgid("User", 7, "attachable")
    ref = Rusp::RailsCompat.locate_sgid(SGID, "attachable")
    assert_equal ["User", 7], ref
    assert_nil Rusp::RailsCompat.locate_sgid(SGID, "other")
    assert_equal "Z2lkOi8vY2FtcGZpcmUvUm9vbXM6Ok9wZW4vNQ", Rusp::RailsCompat.gid_param("Rooms::Open", 5)
    assert_equal ["Rooms::Open", 5], Rusp::RailsCompat.parse_gid("Z2lkOi8vY2FtcGZpcmUvUm9vbXM6Ok9wZW4vNQ")
  end
end
