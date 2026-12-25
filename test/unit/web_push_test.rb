# Rusp::P256 and Rusp::WebPush against published and independent values:
# RFC 8291 appendix A (keys, ECDH, the whole aes128gcm message), an ES256
# signature made by OpenSSL (checked by Rusp::P256.verify), Rusp's own
# signatures checked by Rusp::X509's separate Bignum ECDSA verifier, and
# VAPID tokens taken apart again.
class WebPushTest < Rusp::TestCase
  PLAIN = "When I grow up, I want to be a watermelon"
  AS_PRIV = "yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw"
  AS_PUB = "BP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A8"
  UA_PRIV = "q1dXpw3UpT5VOmu_cf_v6ih07Aems3njxI-JWgLcM94"
  UA_PUB = "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4"
  AUTH = "BTBZMqHH6r4Tts7J_aSIgg"
  SALT = "DGv6ra1nlYgDCS1FRnbzlw"
  FINAL = "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN"
  ECDH = "932acbd63208387133837b0cd995911c3441eb66000998614a592727aef6912b"
  JWS_INPUT = "eyJ0eXAiOiJKV1QiLCJhbGciOiJFUzI1NiJ9.eyJhdWQiOiJodHRwczovL3B1c2guZXhhbXBsZS5uZXQiLCJleHAiOjE0NTM1MjM3NjgsInN1YiI6Im1haWx0bzpwdXNoQGV4YW1wbGUuY29tIn0"
  OPENSSL_SIG = "9727f2db181f2d93da5f94e9033f57b2922f28956c945643f47a5ebc64185297c4b266013388df49bbf7c36f5fb9f415af888237b01c86a8a246db824298af20"

  def b(s)
    Rusp::WebPush.decode64url(s)
  end

  def unhex(h)
    out = "".b
    i = 0
    while i < h.bytesize
      out << h[i, 2].to_s.to_i(16).chr
      i += 2
    end
    out.b
  end

  def test_rfc8291_public_keys
    assert_equal b(AS_PUB), Rusp::P256.public_key(b(AS_PRIV))
    assert_equal b(UA_PUB), Rusp::P256.public_key(b(UA_PRIV))
  end

  def test_rfc8291_ecdh_both_ways
    a = Rusp::P256.shared(b(AS_PRIV), b(UA_PUB))
    u = Rusp::P256.shared(b(UA_PRIV), b(AS_PUB))
    assert_equal ECDH, Digest.hex(a.to_s)
    assert_equal ECDH, Digest.hex(u.to_s)
  end

  def test_rfc8291_message
    body = Rusp::WebPush.encrypt(PLAIN, UA_PUB, AUTH, as_private: b(AS_PRIV), salt: b(SALT))
    assert_equal FINAL, Rusp::WebPush.encode64url(body)
  end

  def test_encrypt_fresh_keys_differ_and_have_the_layout
    one = Rusp::WebPush.encrypt("hello", UA_PUB, AUTH)
    two = Rusp::WebPush.encrypt("hello", UA_PUB, AUTH)
    refute_equal one, two
    assert_equal 86 + 5 + 1 + 16, one.bytesize
    assert_equal "\x00\x00\x10\x00\x41".b, one.byteslice(16, 5)
    assert_equal 4, one.getbyte(21)
  end

  def test_rejects_points_off_the_curve
    bad = b(UA_PUB)
    bad.setbyte(64, bad.getbyte(64) ^ 1)
    assert_nil Rusp::P256.shared(b(AS_PRIV), bad)
    assert_raises(ArgumentError) { Rusp::WebPush.encrypt("x", Rusp::WebPush.encode64url(bad), AUTH) }
  end

  def test_openssl_signature_verifies
    pub = Rusp::P256.public_key(b(UA_PRIV))
    sig = unhex(OPENSSL_SIG)
    assert Rusp::P256.verify(pub, JWS_INPUT, sig)
    refute Rusp::P256.verify(pub, JWS_INPUT + "x", sig)
  end

  def der_int(bytes)
    i = 0
    i += 1 while i < 31 && bytes.getbyte(i) == 0
    v = bytes.byteslice(i, 32 - i).to_s
    v = "\x00".b + v if v.getbyte(0) >= 0x80
    "\x02".b + v.bytesize.chr.b + v
  end

  def test_signatures_check_with_the_x509_verifier
    priv = b(UA_PRIV)
    pub = Rusp::P256.public_key(priv)
    key = Rusp::X509::PublicKey.new(2, 256, nil, nil, Rusp::X509::P256,
                                     Rusp::X509.int_of(pub.byteslice(1, 32).to_s), Rusp::X509.int_of(pub.byteslice(33, 32).to_s))
    3.times do |n|
      msg = JWS_INPUT + n.to_s
      sig = Rusp::P256.sign(priv, msg)
      assert_equal 64, sig.bytesize
      assert Rusp::P256.verify(pub, msg, sig)
      seq = der_int(sig.byteslice(0, 32).to_s) + der_int(sig.byteslice(32, 32).to_s)
      der = "\x30".b + seq.bytesize.chr.b + seq
      assert Rusp::X509.verify(key, Rusp::X509::ECDSA, Rusp::X509::SHA256, msg, der)
      refute Rusp::X509.verify(key, Rusp::X509::ECDSA, Rusp::X509::SHA256, msg + "!", der)
    end
  end

  def test_generated_pairs_agree
    a = Rusp::P256.keypair
    c = Rusp::P256.keypair
    assert_equal 65, a[1].bytesize
    assert_equal Rusp::P256.shared(a[0], c[1]), Rusp::P256.shared(c[0], a[1])
  end

  def test_vapid_authorization
    keys = Rusp::WebPush::Vapid.generate
    vapid = Rusp::WebPush::Vapid.new(subject: "mailto:support@example.com", public_key: keys[0], private_key: keys[1])
    h = vapid.authorization("https://fcm.googleapis.com", 1_700_000_000)
    assert h.start_with?("vapid t=")
    t = h.byteslice(8, h.bytesize - 8).to_s
    comma = t.index(",k=").to_i
    jwt = t.byteslice(0, comma).to_s
    assert_equal keys[0], t.byteslice(comma + 3, t.bytesize - comma - 3).to_s
    parts = jwt.split(".")
    assert_equal 3, parts.size
    assert_equal "{\"typ\":\"JWT\",\"alg\":\"ES256\"}", b(parts[0].to_s)
    claims = JSON.parse(b(parts[1].to_s))
    assert_equal "https://fcm.googleapis.com", claims["aud"]
    assert_equal 1_700_000_000 + 12 * 3600, claims["exp"].to_i
    assert_equal "mailto:support@example.com", claims["sub"]
    assert Rusp::P256.verify(b(keys[0]), parts[0].to_s + "." + parts[1].to_s, b(parts[2].to_s))
    assert_raises(ArgumentError) { Rusp::WebPush::Vapid.new(subject: "x", public_key: UA_PUB, private_key: keys[1]) }
  end
end
