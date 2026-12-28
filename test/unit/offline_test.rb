# The Idempotency-Key table (lib/rusp/offline/idempotency.rb) and the
# offline layer's own answers (lib/rusp/offline/offline.rb): claims, kept
# responses and their replay, expiry, refusals, the updated_at comparison.
class IdempotencyStoreTest < Rusp::TestCase
  def store(slots = 64, bytes = 1024)
    Rusp::IdempotencyStore.new(slots, bytes)
  end

  def response(status, body)
    r = Rusp::Response.new
    r.status = status
    r.content_type = "text/html; charset=utf-8"
    r.body = body
    r
  end

  def wait_ms(n)
    t = Rusp::Native.rusp_now_ms
    x = 0
    x += 1 while Rusp::Native.rusp_now_ms - t < n
    x
  end

  def test_first_request_claims_and_a_repeat_gets_the_kept_response
    st = store
    assert st.ready?
    fp = Rusp::IdempotencyStore.fingerprint("POST", "/posts", "", "post%5Btitle%5D=Hi")
    assert_equal Rusp::IdempotencyStore::CLAIMED, st.claim("k-1", fp, 60_000)
    assert_equal Rusp::IdempotencyStore::RUNNING, st.claim("k-1", fp, 60_000), "still running"
    r = response(303, "")
    r.headers["Location"] = "/posts/7"
    assert_equal 1, st.complete("k-1", Rusp::Offline.head_of(r), r.body, 60_000)
    assert_equal Rusp::IdempotencyStore::DONE, st.claim("k-1", fp, 60_000)
    again = Rusp::Offline.replay(st.fetch("k-1"))
    refute_nil again
    assert_equal 303, again.status
    assert_equal "/posts/7", again.headers["Location"]
    assert_equal "true", again.headers["Idempotent-Replayed"]
    assert_equal 1, st.live_count
  end

  def test_the_body_and_headers_come_back_byte_for_byte
    st = store
    fp = Rusp::IdempotencyStore.fingerprint("POST", "/api/posts", "Bearer t", "{\"title\":\"é\"}")
    st.claim("json", fp, 60_000)
    r = Rusp::Response.new
    r.status = 201
    r.content_type = "application/json; charset=utf-8"
    r.body = "{\"id\":5,\"title\":\"é\"}"
    r.headers["X-Custom"] = "a: b"
    st.complete("json", Rusp::Offline.head_of(r), r.body, 60_000)
    again = Rusp::Offline.replay(st.fetch("json"))
    assert_equal 201, again.status
    assert_equal "application/json; charset=utf-8", again.content_type
    assert_equal "{\"id\":5,\"title\":\"é\"}", again.body
    assert_equal "a: b", again.headers["X-Custom"]
    assert_nil again.headers["X-Rusp-Replay-Truncated"]
  end

  def test_a_redirect_without_a_content_type_comes_back
    st = store
    st.claim("redir", 7, 60_000)
    r = Rusp::Response.new
    r.status = 302
    r.content_type = ""
    r.headers["Location"] = "/posts/1"
    st.complete("redir", Rusp::Offline.head_of(r), "", 60_000)
    again = Rusp::Offline.replay(st.fetch("redir"))
    refute_nil again
    assert_equal 302, again.status
    assert_equal "", again.content_type
    assert_equal "/posts/1", again.headers["Location"]
    assert_equal "", again.body
  end

  def test_a_different_request_under_a_used_key_is_refused
    st = store
    a = Rusp::IdempotencyStore.fingerprint("POST", "/posts", "", "title=a")
    b = Rusp::IdempotencyStore.fingerprint("POST", "/posts", "", "title=b")
    refute_equal a, b
    st.claim("k", a, 60_000)
    st.complete("k", Rusp::Offline.head_of(response(201, "x")), "x", 60_000)
    assert_equal Rusp::IdempotencyStore::MISMATCH, st.claim("k", b, 60_000)
    assert_equal Rusp::IdempotencyStore::DONE, st.claim("k", a, 60_000)
  end

  def test_a_released_claim_runs_again
    st = store
    fp = Rusp::IdempotencyStore.fingerprint("PATCH", "/posts/1", "", "")
    st.claim("again", fp, 60_000)
    assert st.release("again")
    refute st.release("again"), "nothing left to release"
    assert_equal Rusp::IdempotencyStore::CLAIMED, st.claim("again", fp, 60_000)
    assert_equal "", st.fetch("again"), "a running claim has nothing kept"
  end

  def test_kept_responses_expire
    st = store
    fp = Rusp::IdempotencyStore.fingerprint("POST", "/x", "", "")
    st.claim("ttl", fp, 60_000)
    st.complete("ttl", Rusp::Offline.head_of(response(200, "ok")), "ok", 5)
    assert_equal Rusp::IdempotencyStore::DONE, st.claim("ttl", fp, 60_000)
    wait_ms(15)
    assert_equal "", st.fetch("ttl")
    assert_equal Rusp::IdempotencyStore::CLAIMED, st.claim("ttl", fp, 60_000), "expired: a new claim"
  end

  def test_a_claim_whose_worker_died_is_taken_over
    st = store
    fp = Rusp::IdempotencyStore.fingerprint("POST", "/x", "", "")
    st.claim("stale", fp, 5)
    wait_ms(15)
    assert_equal Rusp::IdempotencyStore::CLAIMED, st.claim("stale", fp, 60_000)
  end

  def test_a_long_response_keeps_its_head_only
    st = store(64, 300)
    fp = Rusp::IdempotencyStore.fingerprint("POST", "/big", "", "")
    st.claim("big", fp, 60_000)
    body = "x" * 1000
    r = response(201, body)
    r.headers["Location"] = "/big/1"
    assert_equal 2, st.complete("big", Rusp::Offline.head_of(r), body, 60_000)
    again = Rusp::Offline.replay(st.fetch("big"))
    assert_equal 201, again.status
    assert_equal "/big/1", again.headers["Location"]
    assert_equal "", again.body
    assert_equal "1", again.headers["X-Rusp-Replay-Truncated"]
  end

  def test_keys_that_do_not_fit_are_invalid
    st = store
    assert_equal Rusp::IdempotencyStore::INVALID, st.claim("", 1, 60_000)
    assert_equal Rusp::IdempotencyStore::INVALID, st.claim("k" * 201, 1, 60_000)
    assert_equal Rusp::IdempotencyStore::CLAIMED, st.claim("k" * 200, 1, 60_000)
  end

  def test_a_set_of_running_claims_is_full_and_done_entries_are_evicted
    st = store(8, 512) # one set of 8
    i = 0
    while i < 8
      assert_equal Rusp::IdempotencyStore::CLAIMED, st.claim("run-#{i}", 1, 60_000)
      i += 1
    end
    assert_equal Rusp::IdempotencyStore::FULL, st.claim("one-more", 1, 60_000), "running claims are never evicted"
    st.complete("run-3", Rusp::Offline.head_of(response(200, "")), "", 1_000)
    st.complete("run-5", Rusp::Offline.head_of(response(200, "")), "", 60_000)
    assert_equal Rusp::IdempotencyStore::CLAIMED, st.claim("one-more", 1, 60_000)
    assert_equal "", st.fetch("run-3"), "the done entry expiring first made room"
    refute_equal "", st.fetch("run-5")
  end

  def test_keys_spread_over_the_sets
    st = store(4096, 256)
    seen = [0].first(0)
    i = 0
    while i < 200
      seen << st.set_of("key-#{i}")
      i += 1
    end
    assert seen.uniq.size > 130, "200 keys over 512 sets land in #{seen.uniq.size} (about 165 expected)"
  end
end

class OfflineAnswersTest < Rusp::TestCase
  def test_refusals_are_json_with_a_retry_hint
    r = Rusp::Offline.refusal(409, "running", "1")
    assert_equal 409, r.status
    assert_equal "1", r.headers["Retry-After"]
    assert_match(/"error":"running"/, r.body)
    assert_equal "running", r.headers["X-Rusp-Idempotency"], "the running answer is marked"
    r2 = Rusp::Offline.refusal(422, "mismatch", "")
    assert_nil r2.headers["X-Rusp-Idempotency"]
    assert_nil r2.headers["Retry-After"]
  end

  def test_replay_refuses_what_is_not_a_kept_response
    assert_nil Rusp::Offline.replay("")
    assert_nil Rusp::Offline.replay("Fno head end")
  end

  def test_updated_at_preconditions_compare_to_the_shared_precision
    assert Rusp::Offline.same_time?("2026-12-26 10:00:00.123456", "2026-12-26T10:00:00.123Z")
    assert Rusp::Offline.same_time?("2026-12-26 10:00:00", "2026-12-26 10:00:00.999")
    refute Rusp::Offline.same_time?("2026-12-26 10:00:01", "2026-12-26 10:00:00")
    refute Rusp::Offline.same_time?("2026-12-26 10:00:00.124", "2026-12-26T10:00:00.123Z")
    refute Rusp::Offline.same_time?("yesterday", "today")
  end
end
