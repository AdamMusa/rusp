# WebSocket framing (RFC 6455) and the supervisor's broadcast records.
class WebSocketTest < Rusp::TestCase
  def test_accept_key_matches_the_rfc_example
    assert_equal "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", Rusp::WS.accept_key("dGhlIHNhbXBsZSBub25jZQ==")
  end

  def test_frame_length_encodings
    [0, 1, 125, 126, 127, 65_535, 65_536, 70_000].each do |n|
      f = Rusp::WS.frame(1, "x" * n)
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
    close = Rusp::WS.frame(8, "\x03\xE8".b)
    assert_equal [0x88, 2, 0x03, 0xE8], close.bytes
    pong = Rusp::WS.frame(0xA, "")
    assert_equal [0x8A, 0], pong.bytes
  end

  def test_utf8_payload_is_framed_by_bytes
    f = Rusp::WS.frame(1, "héllo ✓")
    assert_equal "héllo ✓".bytesize, f.getbyte(1)
  end

  def test_prefixed_frames_of_every_length_encoding
    [10, 200, 70_000].each do |n|
      body = "\"" + ("é" * n) + "\""
      want = ("{\"identifier\":\"i\",\"message\":" + body + "}").b
      f = Rusp::WS.prefixed_frame("{\"identifier\":\"i\",\"message\":", body)
      assert_equal 0x81, f.getbyte(0)
      hdr = f.getbyte(1) < 126 ? 2 : (f.getbyte(1) == 126 ? 4 : 10)
      assert_equal want, f.byteslice(hdr, f.bytesize - hdr).to_s.b
    end
  end

  def test_message_frame_envelope
    f = Rusp::WS.message_frame("\"{\\\"channel\\\":\\\"C\\\"}\"", "{\"a\":1}")
    payload = f.byteslice(2, f.bytesize - 2).to_s.force_encoding(Encoding::UTF_8)
    h = JSON.parse(payload)
    assert_equal "{\"channel\":\"C\"}", h["identifier"]
    assert_equal 1, h["message"]["a"]
  end
end

class HubTest < Rusp::TestCase
  def records(buf)
    got = []
    used = Rusp::Hub.each_record(buf) { |s, p, raw| got << [s, p, raw] }
    [used, got]
  end

  def test_record_of_a_long_payload
    long = "\u2713" * 5000
    rec = Rusp::Hub.record("room:1", long).b
    used, got = records(rec)
    assert_equal rec.bytesize, used
    assert_equal 1, got.size
    assert_equal "room:1", got[0][0]
    assert_equal long.b, got[0][1].b
  end

  def test_round_trip_of_several_records
    buf = Rusp::Hub.record("room:1", "{\"a\":1}") + Rusp::Hub.record("ré", "\"✓\"") + Rusp::Hub.record("", "")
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
    full = Rusp::Hub.record("stream", "payload").b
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

class EscapingTest < Rusp::TestCase
  def test_escape_html
    assert_equal "&lt;a href=&quot;x&quot;&gt;Tom &amp; Jerry&#39;s&lt;/a&gt;", Rusp.escape_html("<a href=\"x\">Tom & Jerry's</a>")
    assert_equal "plain", Rusp.escape_html("plain")
    assert_equal "&lt;b&gt;", Rusp.out("<b>")
    assert_equal "<b>", Rusp.out(Rusp.raw("<b>"))
  end

  def test_secure_compare
    assert Rusp.secure_compare("abc", "abc")
    refute Rusp.secure_compare("abc", "abd")
    refute Rusp.secure_compare("abc", "abcd")
    assert Rusp.secure_compare("", "")
  end

  def test_hmac_sha256_known_vectors
    # RFC 4231 test case 2
    assert_equal "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
                 Rusp.hmac_sha256_hex("Jefe", "what do ya want for nothing?")
    # a key longer than the block size is hashed first (RFC 4231 case 6)
    assert_equal "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54",
                 Rusp.hmac_sha256_hex("\xaa".b * 131, "Test Using Larger Than Block-Size Key - Hash Key First")
  end

  def test_cookie_value_escaping
    assert_equal "a%20b%3Bc%2C", Rusp::Cookies.escape("a b;c,")
    assert_equal "plain-value_1.2", Rusp::Cookies.escape("plain-value_1.2")
  end
end

# The cable message fast path: whatever it accepts it must read exactly as
# JSON.parse does; anything else it leaves to JSON.parse.
class CableScannerTest < Rusp::TestCase
  def scan(text)
    b = IO::Buffer.new(text.bytesize + 8)
    b.set_string(text, 3)
    sc = Rusp::CableScanner.new
    ok = sc.message(b, 3, 3 + text.bytesize)
    [ok, sc, b]
  end

  def envelope(data, ident = "{\"channel\":\"C\"}")
    JSON.generate({ "command" => "message", "identifier" => ident, "data" => data })
  end

  def test_the_common_message_is_taken_whole
    data = JSON.generate({ "action" => "echo", "body" => "hello", "id" => 42, "t" => 1_766_400_000_123_456_789,
                           "neg" => -7, "ok" => true, "no" => false, "nothing" => nil })
    ok, sc, b = scan(envelope(data))
    assert ok
    assert_equal "echo", sc.action
    assert_equal JSON.parse(data), sc.table(b)
    assert_equal "{\\\"channel\\\":\\\"C\\\"}", b.get_string(sc.id_off, sc.id_len)
  end

  # The view an action gets reads as the Hash does, and writes it as
  # JSON.generate does (keys once, the last value of a repeated one, the
  # HTML-safe escapes).
  def test_the_data_view
    data = "{\"action\":\"echo\",\"body\":\"<b>&amp;</b>\",\"id\":-0,\"n\":9223372036854775807,\"ok\":true,\"id\":7,\"z\":null}"
    # (the envelope as a browser's JSON.stringify writes it: < > & raw;
    # JSON.generate would escape them, a shape the scanner leaves to JSON)
    text = "{\"command\":\"message\",\"identifier\":\"x\",\"data\":\"" + data.gsub("\"", "\\\"") + "\"}"
    ok, sc, b = scan(text)
    assert ok
    v = Rusp::CableData.new
    v.rusp_view(b, sc.tok, Rusp::WsNative.rusp_ws_loop(-1, 1 << 20))
    h = JSON.parse(data)
    assert_equal h, v.rusp_hash
    assert_equal 7, v["id"]
    assert_equal "<b>&amp;</b>", v["body"]
    assert_equal true, v["ok"]
    assert_nil v["z"]
    assert_nil v["missing"]
    assert_nil v[:body]
    assert v.key?("z")
    refute v.key?("missing")
    assert_equal JSON.generate(h), v.rusp_json
    v.rusp_end
    assert_raises(Rusp::Error) { v["id"] }
    w = Rusp::CableData.wrap(h)
    assert_equal 7, w["id"]
    assert_equal JSON.generate(h), w.rusp_json
  end

  def test_keys_in_any_order_and_spaces
    text = "{ \"data\" : \"{\\\"action\\\": \\\"speak\\\" , \\\"n\\\":1}\" , \"identifier\":\"x\", \"command\":\"message\" }"
    ok, sc, _b = scan(text)
    assert ok
    assert_equal "speak", sc.action
    assert_equal 1, sc.table(_b)["n"]
  end

  def test_shapes_left_to_json
    [envelope(JSON.generate({ "action" => "a", "f" => 1.5 })),           # a float
     envelope(JSON.generate({ "action" => "a", "x" => { "y" => 1 } })),  # nested
     envelope(JSON.generate({ "action" => "a", "s" => "q\"uote" })),     # an escape inside
     envelope(JSON.generate({ "action" => "a", "s" => "café" })),        # non-ASCII (UTF-8 check)
     envelope(JSON.generate({ "action" => 5 })),                         # action not a string
     envelope(JSON.generate({ "n" => 12_345_678_901_234_567_890 })),     # past 2**63
     JSON.generate({ "command" => "subscribe", "identifier" => "x" }),   # another command
     JSON.generate({ "command" => "message", "identifier" => "x", "data" => "{}", "extra" => "1" }),
     "{\"command\":\"message\",\"identifier\":\"\\q\",\"data\":\"{}\"}",  # a bad escape
     "{\"command\":\"message\",\"identifier\":\"x\",\"data\":\"{}\"} x",   # trailing bytes
     "{\"command\":\"message\",\"identifier\":\"x\",\"data\":\"{\\\"a\"b\\\":1}\"}", # bare quote
     "{\"command\":\"message\",\"identifier\":\"x\",\"data\":\"{\\\"n\\\":01}\"}"].each do |text|
      ok, _sc, _b = scan(text)
      refute ok, text
    end
  end

  def test_integer_edges
    ok, sc, b = scan(envelope("{\"n\":9223372036854775807,\"m\":-9223372036854775807,\"z\":-0}"))
    assert ok
    t = sc.table(b)
    assert_equal 9_223_372_036_854_775_807, t["n"]
    assert_equal(-9_223_372_036_854_775_807, t["m"])
    assert_equal 0, t["z"]
    ok, _sc, _b = scan(envelope("{\"n\":9223372036854775808}"))
    refute ok
  end

  def test_empty_data_object
    ok, sc, b = scan(envelope("{}"))
    assert ok
    assert_equal "", sc.action
    assert_empty sc.table(b)
  end
end

# The shared-memory rings between workers.
class HubRingTest < Rusp::TestCase
  def test_bytes_round_trip_and_wrap
    base = Rusp::CableNative.rusp_hub_create(3, 2, 4096)
    refute_equal 0, base
    buf = IO::Buffer.new(8192)
    msg = "x" * 1000 + "end"
    got = +""
    10.times do
      w = Rusp::CableNative.rusp_hub_put(base, 2, 1, msg, 0, msg.bytesize)
      assert_equal msg.bytesize, w
      n = Rusp::CableNative.rusp_hub_get(base, 1, 2, buf, 8192)
      got << buf.get_string(0, n)
    end
    assert_equal msg * 10, got
    assert_equal 0, Rusp::CableNative.rusp_hub_get(base, 1, 2, buf, 8192)
  end

  # Broadcasts went to the workers in a 64-bit mask of consumer slots, so
  # a worker past the 62nd never heard one. Each slot is asked on its own.
  def test_every_consumer_slot_is_a_target_past_the_62nd
    base = Rusp::CableNative.rusp_hub_create(2, 70, 4096)
    refute_equal 0, base
    bit = Rusp::CableNative.rusp_hub_bit("room:1")
    [5, 62, 63, 69].each do |j|
      Rusp::CableNative.rusp_hub_set_alive(base, j, 1)
      Rusp::CableNative.rusp_hub_sub_begin
      Rusp::CableNative.rusp_hub_sub_stage(bit)
      Rusp::CableNative.rusp_hub_sub_commit(base, j)
    end
    Rusp::CableNative.rusp_hub_set_alive(base, 64, 1) # live, not subscribed
    assert_equal 4, Rusp::CableNative.rusp_hub_targets(base, 0, bit)
    assert_equal 1, Rusp::CableNative.rusp_hub_wants(base, 0, 69, bit)
    assert_equal 1, Rusp::CableNative.rusp_hub_wants(base, 0, 63, bit)
    assert_equal 0, Rusp::CableNative.rusp_hub_wants(base, 0, 64, bit)
    assert_equal 1, Rusp::CableNative.rusp_hub_wants(base, 0, 64, -1) # a framework record: every live one
    assert_equal 0, Rusp::CableNative.rusp_hub_wants(base, 69, 69, bit) # never itself
    assert_equal 0, Rusp::CableNative.rusp_hub_wants(base, 0, 70, bit) # no such slot
    assert_equal 3, Rusp::CableNative.rusp_hub_targets(base, 62, bit)
    assert_equal 0, Rusp::CableNative.rusp_hub_backlogged(base, 0, bit)
    Rusp::CableNative.rusp_hub_set_backlog(base, 69, 1)
    assert_equal 1, Rusp::CableNative.rusp_hub_backlogged(base, 0, bit)
  end

  def test_a_full_ring_takes_what_fits
    base = Rusp::CableNative.rusp_hub_create(2, 2, 4096)
    big = "y" * 5000
    assert_equal 4096, Rusp::CableNative.rusp_hub_put(base, 0, 1, big, 0, 5000)
    assert_equal 0, Rusp::CableNative.rusp_hub_put(base, 0, 1, big, 4096, 904)
    buf = IO::Buffer.new(8192)
    assert_equal 4096, Rusp::CableNative.rusp_hub_get(base, 1, 0, buf, 8192)
    assert_equal 904, Rusp::CableNative.rusp_hub_put(base, 0, 1, big, 4096, 904)
  end

  # A record left half written (its producer died, or gave up waiting for
  # room) used to run into the next one: the next record's stream and
  # payload were read as the rest of the first -- one stream's data
  # delivered to another's subscribers. A producer that starts afresh
  # resyncs; the consumer reads nothing new until it has dropped the half.
  def test_a_producer_that_starts_afresh_voids_its_half_record
    base = Rusp::CableNative.rusp_hub_create(2, 2, 4096)
    buf = IO::Buffer.new(8192)
    a = Rusp::Hub.record("public_room", "a" * 5000)
    assert_equal 4096, Rusp::CableNative.rusp_hub_put(base, 0, 1, a, 0, a.bytesize)
    assert_equal 4096, Rusp::CableNative.rusp_hub_get(base, 1, 0, buf, 8192) # (the consumer holds the half)
    Rusp::CableNative.rusp_hub_resync(base, 0, -1)
    b = Rusp::Hub.record("user_42", "{\"secret\":\"s3cr3t\"}")
    assert_equal b.bytesize, Rusp::CableNative.rusp_hub_put(base, 0, 1, b, 0, b.bytesize)
    assert_equal 0, Rusp::CableNative.rusp_hub_get(base, 1, 0, buf, 8192), "nothing past an unseen epoch"
    assert_equal 1, Rusp::CableNative.rusp_hub_restarted(base, 1, 0)
    assert_equal 0, Rusp::CableNative.rusp_hub_restarted(base, 1, 0)
    n = Rusp::CableNative.rusp_hub_get(base, 1, 0, buf, 8192)
    assert_equal b, buf.get_string(0, n)
  end

  def test_unread_bytes_before_a_resync_are_skipped
    base = Rusp::CableNative.rusp_hub_create(3, 2, 4096)
    buf = IO::Buffer.new(8192)
    whole = Rusp::Hub.record("s", "x" * 3000)
    assert_equal whole.bytesize, Rusp::CableNative.rusp_hub_put(base, 2, 1, whole, 0, whole.bytesize)
    half = Rusp::Hub.record("t", "y" * 3000)
    took = Rusp::CableNative.rusp_hub_put(base, 2, 1, half, 0, half.bytesize)
    assert took > 0 && took < half.bytesize, "half of it fits"
    Rusp::CableNative.rusp_hub_resync(base, 2, 1)
    assert_equal 1, Rusp::CableNative.rusp_hub_restarted(base, 1, 2)
    assert_equal 0, Rusp::CableNative.rusp_hub_get(base, 1, 2, buf, 8192)
    c = Rusp::Hub.record("u", "z")
    Rusp::CableNative.rusp_hub_put(base, 2, 1, c, 0, c.bytesize)
    n = Rusp::CableNative.rusp_hub_get(base, 1, 2, buf, 8192)
    assert_equal c, buf.get_string(0, n)
    assert_equal 3, Rusp::CableNative.rusp_hub_nprod(base)
  end

  def test_reset_drops_what_a_dead_receiver_left
    base = Rusp::CableNative.rusp_hub_create(2, 2, 4096)
    Rusp::CableNative.rusp_hub_put(base, 0, 1, "stale", 0, 5)
    Rusp::CableNative.rusp_hub_reset(base, 1)
    buf = IO::Buffer.new(64)
    assert_equal 0, Rusp::CableNative.rusp_hub_get(base, 1, 0, buf, 64)
  end
end
