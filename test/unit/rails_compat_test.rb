# Facet::RailsCompat against tokens Rails itself makes: PBKDF2-HMAC-SHA256
# (RFC 7914's vector), and a signed id, a signed cookie, a turbo-rails
# stream name and a signed GlobalID made by Rails 8.1 (ActiveSupport
# MessageVerifier) under SECRET_KEY_BASE = "0123456789abcdef" * 8.
class RailsCompatTest < Facet::TestCase
  SECRET = "0123456789abcdef" * 8
  SID = "eyJfcmFpbHMiOnsiZGF0YSI6NDIsInB1ciI6InVzZXIvYXZhdGFyIn19--d88a50dc8ac4631883ed5771a9a1be61de599f7ebf36114b3e806ea4c54cfcb8"
  COOKIE = "eyJfcmFpbHMiOnsibWVzc2FnZSI6IkluUnZhekV5TXlJPSIsImV4cCI6IjIwOTktMDEtMDFUMDA6MDA6MDAuMDAwWiIsInB1ciI6ImNvb2tpZS5zZXNzaW9uX3Rva2VuIn19--cb6ca72b42f97aba95459c548c2cc9320e04db99"
  STREAM = "InJvb21zIg==--9c54584bdecc68fb9832120bbc8dee2525334759d93c48d3013e64166894e135"
  SGID = "eyJfcmFpbHMiOnsiZGF0YSI6ImdpZDovL2NhbXBmaXJlL1VzZXIvNyIsInB1ciI6ImF0dGFjaGFibGUifX0=--5d9456d5229b0e10db8442275feab5ccbab3be30"

  def setup
    ENV["SECRET_KEY_BASE"] = SECRET
    Facet::RailsCompat.enable!("campfire")
  end

  def teardown
    Facet::RailsCompat.enable!("")
    ENV.delete("SECRET_KEY_BASE")
  end

  def test_pbkdf2_sha256_two_blocks
    dk = Facet::RailsCompat.pbkdf2_sha256("passwd", "salt", 1, 64)
    assert_equal "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783", Digest.hex(dk)
  end

  def test_signed_id_matches_rails
    assert_equal SID, Facet::RailsCompat.signed_id("User", 42, "avatar", 0)
    assert_equal 42, Facet::RailsCompat.verify_signed_id("User", SID, "avatar")
    assert_nil Facet::RailsCompat.verify_signed_id("User", SID, "transfer")
    assert_nil Facet::RailsCompat.verify_signed_id("User", SID.sub("--d8", "--d9"), "avatar")
  end

  def test_signed_cookie_verifies_and_round_trips
    assert_equal "tok123", Facet::RailsCompat.verify_cookie("session_token", COOKIE)
    assert_nil Facet::RailsCompat.verify_cookie("other", COOKIE)
    made = Facet::RailsCompat.sign_cookie("session_token", "abc", 3600)
    assert_equal "abc", Facet::RailsCompat.verify_cookie("session_token", made)
    expired = Facet::RailsCompat.sign_cookie("session_token", "abc", -10)
    assert_equal "abc", Facet::RailsCompat.verify_cookie("session_token", Facet::RailsCompat.sign_cookie("session_token", "abc", 0))
    assert_nil Facet::RailsCompat.verify_cookie("session_token", expired.sub("--", "-x-")) # tampered
  end

  def test_stream_names_and_global_ids
    assert_equal STREAM, Facet::RailsCompat.sign_stream("rooms")
    assert_equal "rooms", Facet::RailsCompat.verify_stream(STREAM)
    assert_equal SGID, Facet::RailsCompat.sgid("User", 7, "attachable")
    ref = Facet::RailsCompat.locate_sgid(SGID, "attachable")
    assert_equal ["User", 7], ref
    assert_nil Facet::RailsCompat.locate_sgid(SGID, "other")
    assert_equal "Z2lkOi8vY2FtcGZpcmUvUm9vbXM6Ok9wZW4vNQ", Facet::RailsCompat.gid_param("Rooms::Open", 5)
    assert_equal ["Rooms::Open", 5], Facet::RailsCompat.parse_gid("Z2lkOi8vY2FtcGZpcmUvUm9vbXM6Ok9wZW4vNQ")
  end

  # The hash form of a signed GlobalID ({"gid", "purpose", "expires_at"})
  # inside a purpose-bound message: its own expiry is honoured too. (The
  # bare hash form, without the envelope, is refused when a purpose is
  # asked for.)
  def test_legacy_signed_global_id_expiry
    legacy = lambda do |exp|
      json = "{\"gid\":\"gid://campfire/User/7\",\"purpose\":\"attachable\",\"expires_at\":" + exp + "}"
      Facet::RailsCompat.generate(json, "attachable", "", "signed_global_ids", false, true, true)
    end
    assert_nil Facet::RailsCompat.locate_sgid(legacy.call("\"2001-01-01T00:00:00.000Z\""), "attachable"), "expired"
    assert_equal ["User", 7], Facet::RailsCompat.locate_sgid(legacy.call("\"2999-01-01T00:00:00.000Z\""), "attachable")
    assert_equal ["User", 7], Facet::RailsCompat.locate_sgid(legacy.call("null"), "attachable"), "no expiry"
    assert_nil Facet::RailsCompat.locate_sgid(legacy.call("null"), "other")
    bare = Facet::RailsCompat.generate("{\"gid\":\"gid://campfire/User/7\",\"purpose\":\"attachable\"}", "", "", "signed_global_ids", false, true, true)
    assert_nil Facet::RailsCompat.locate_sgid(bare, "attachable"), "no envelope: refused"
  end

  # Tampering, the wrong purpose and expiry, on every token kind.
  def test_tampered_wrong_purpose_and_expired_tokens_fail
    sid = Facet::RailsCompat.signed_id("User", 42, "avatar", 3600)
    assert_equal 42, Facet::RailsCompat.verify_signed_id("User", sid, "avatar")
    assert_nil Facet::RailsCompat.verify_signed_id("Post", sid, "avatar"), "another model"
    old = Facet::RailsCompat.generate("42", "user/avatar", "2001-01-01T00:00:00.000Z", "active_record/signed_id", true, true, false)
    assert_nil Facet::RailsCompat.verify_signed_id("User", old, "avatar"), "expired"
    parts = sid.split("--")
    body = parts[0].to_s
    mac = parts[1].to_s
    assert_nil Facet::RailsCompat.verify_signed_id("User", body + "x--" + mac, "avatar")
    assert_nil Facet::RailsCompat.verify_signed_id("User", body + "--" + mac[0, 63], "avatar")
    assert_nil Facet::RailsCompat.verify_signed_id("User", "", "avatar")
    assert_nil Facet::RailsCompat.verify_stream(STREAM.sub("--9c", "--9d"))
    assert_nil Facet::RailsCompat.verify_cookie("session_token", COOKIE.sub("eyJf", "eyJg"))
  end
end
