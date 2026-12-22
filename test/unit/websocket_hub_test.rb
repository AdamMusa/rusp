# WebSocket framing (RFC 6455) and the supervisor's broadcast records.
class WebSocketTest < Facet::TestCase
  def test_accept_key_matches_the_rfc_example
    assert_equal "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", Facet::WS.accept_key("dGhlIHNhbXBsZSBub25jZQ==")
  end

  def test_frame_length_encodings
    [0, 1, 125, 126, 127, 65_535, 65_536, 70_000].each do |n|
      f = Facet::WS.frame(1, "x" * n)
      assert_equal 0x81, f.getbyte(0)
      if n < 126
        assert_equal n, f.getbyte(1)
        assert_equal n + 2, f.bytesize
      elsif n < 65_536
        assert_equal 126, f.getbyte(1)
        assert_equal n, (f.getbyte(2) << 8) | f.getbyte(3)
        assert_equal n + 4, f.bytesize
      else
        assert_equal 127, f.getbyte(1)
        len = 0
        k = 2
        while k < 10
          len = (len << 8) | f.getbyte(k)
          k += 1
        end
        assert_equal n, len
        assert_equal n + 10, f.bytesize
      end
    end
  end

  def test_control_and_binary_frames
    close = Facet::WS.frame(8, "\x03\xE8".b)
    assert_equal [0x88, 2, 0x03, 0xE8], close.bytes
    pong = Facet::WS.frame(0xA, "")
    assert_equal [0x8A, 0], pong.bytes
  end

  def test_utf8_payload_is_framed_by_bytes
    f = Facet::WS.frame(1, "héllo ✓")
    assert_equal "héllo ✓".bytesize, f.getbyte(1)
  end

  def test_message_frame_envelope
    f = Facet::WS.message_frame("\"{\\\"channel\\\":\\\"C\\\"}\"", "{\"a\":1}")
    payload = f.byteslice(2, f.bytesize - 2).to_s.force_encoding(Encoding::UTF_8)
    h = JSON.parse(payload)
    assert_equal "{\"channel\":\"C\"}", h["identifier"]
    assert_equal 1, h["message"]["a"]
  end
end

class HubTest < Facet::TestCase
  def records(buf)
    got = []
    used = Facet::Hub.each_record(buf) { |s, p, raw| got << [s, p, raw] }
    [used, got]
  end

  def test_round_trip_of_several_records
    buf = Facet::Hub.record("room:1", "{\"a\":1}") + Facet::Hub.record("ré", "\"✓\"") + Facet::Hub.record("", "")
    buf = buf.b # as read from the socket
    used, got = records(buf)
    assert_equal buf.bytesize, used
    assert_equal 3, got.size
    assert_equal "room:1", got[0][0]
    assert_equal "{\"a\":1}", got[0][1]
    assert_equal "ré", got[1][0]
    assert_equal "\"✓\"", got[1][1]
    assert_equal "", got[2][0]
  end

  def test_partial_record_waits
    full = Facet::Hub.record("stream", "payload").b
    i = 0
    while i < full.bytesize
      used, got = records(full.byteslice(0, i).to_s)
      assert_equal 0, used, "prefix of #{i} bytes"
      assert_empty got
      i += 1
    end
    one = full + full.byteslice(0, 5).to_s
    used, got = records(one)
    assert_equal full.bytesize, used
    assert_equal 1, got.size
  end
end

class EscapingTest < Facet::TestCase
  def test_escape_html
    assert_equal "&lt;a href=&quot;x&quot;&gt;Tom &amp; Jerry&#39;s&lt;/a&gt;", Facet.escape_html("<a href=\"x\">Tom & Jerry's</a>")
    assert_equal "plain", Facet.escape_html("plain")
    assert_equal "&lt;b&gt;", Facet.out("<b>")
    assert_equal "<b>", Facet.out(Facet.raw("<b>"))
  end

  def test_secure_compare
    assert Facet.secure_compare("abc", "abc")
    refute Facet.secure_compare("abc", "abd")
    refute Facet.secure_compare("abc", "abcd")
    assert Facet.secure_compare("", "")
  end

  def test_hmac_sha256_known_vectors
    # RFC 4231 test case 2
    assert_equal "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
                 Facet.hmac_sha256_hex("Jefe", "what do ya want for nothing?")
    # a key longer than the block size is hashed first (RFC 4231 case 6)
    assert_equal "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54",
                 Facet.hmac_sha256_hex("\xaa".b * 131, "Test Using Larger Than Block-Size Key - Hash Key First")
  end

  def test_cookie_value_escaping
    assert_equal "a%20b%3Bc%2C", Facet::Cookies.escape("a b;c,")
    assert_equal "plain-value_1.2", Facet::Cookies.escape("plain-value_1.2")
  end
end
