# Black-box tests for a compiled Rusp binary (the blog example).
# Runs under CRuby: it starts the native server, talks raw HTTP to it, and
# checks routing, controllers, HTTP edge cases and fault tolerance.
#
#   ruby test/integration_test.rb build/blog
require "minitest/autorun"
require "socket"
require "json"
require "timeout"

BIN = File.expand_path(ARGV.shift || "build/blog")
PORT = (ENV["RUSP_TEST_PORT"] || (7400 + rand(400))).to_i

module Server
  def self.start(env = {})
    log = File.open(File.join(Dir.tmpdir, "rusp-test-#{PORT}.log"), "w")
    defaults = {
      "PORT" => PORT.to_s, "RUSP_WORKERS" => "1", "RUSP_THREADS" => "2", "SECRET_KEY_BASE" => "i" * 64,
      "RUSP_HEADER_TIMEOUT_MS" => "1500", "RUSP_KEEPALIVE_TIMEOUT_MS" => "3000",
      "RUSP_MAX_BODY_BYTES" => "65536", "RUSP_SHUTDOWN_GRACE_MS" => "3000"
    }
    pid = Process.spawn(defaults.merge(env), [BIN, BIN], out: log, err: log)
    Timeout.timeout(5) do
      begin
        TCPSocket.new("127.0.0.1", PORT).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    @log_path = log.path
    pid
  end

  def self.log
    File.read(@log_path)
  end

  def self.workers(master)
    `pgrep -P #{master}`.split.map(&:to_i)
  end
end

require "tmpdir"
MASTER = Server.start
Minitest.after_run do
  Process.kill("TERM", MASTER) rescue nil
  Process.wait(MASTER) rescue nil
end

# Minimal raw HTTP/1.1 client: we want to see exactly what goes on the wire.
class Client
  Resp = Struct.new(:status, :headers, :body)

  def initialize
    @s = TCPSocket.new("127.0.0.1", PORT)
  end

  def close = @s.close

  def raw(bytes)
    @s.write(bytes)
    self
  end

  def request(verb, path, body: nil, headers: {})
    h = { "Host" => "test" }.merge(headers)
    h["Content-Length"] = body.bytesize.to_s if body
    head = "#{verb} #{path} HTTP/1.1\r\n" + h.map { |k, v| "#{k}: #{v}\r\n" }.join + "\r\n"
    @s.write(head + (body || ""))
    read_response(head_only: verb == "HEAD")
  end

  def read_response(head_only: false)
    Timeout.timeout(5) do
      status_line = @s.gets("\r\n") or return nil
      status = status_line.split(" ")[1].to_i
      headers = {}
      while (line = @s.gets("\r\n")) && line != "\r\n"
        k, v = line.chomp.split(": ", 2)
        headers[k.downcase] = v
      end
      len = headers["content-length"].to_i
      body = head_only || len.zero? ? "" : @s.read(len)
      Resp.new(status, headers, body)
    end
  end

  def eof?
    Timeout.timeout(5) { @s.read(1).nil? }
  rescue Errno::ECONNRESET
    true
  end
end

def http(verb, path, **opts)
  c = Client.new
  r = c.request(verb, path, **opts)
  c.close
  r
end

class RoutingAndControllersTest < Minitest::Test
  def test_root_renders_html
    r = http("GET", "/")
    assert_equal 200, r.status
    assert_match "text/html", r.headers["content-type"]
    assert_match "<h1>Rusp blog</h1>", r.body
    assert r.headers["date"], "Date header"
  end

  # `rusp build` rewrites a one-line `render json: x`; an argument that
  # goes on past its line (a leading `.` or `&.` on the next line, a
  # trailing operator, backslash or comma, a heredoc) must reach render whole.
  def test_render_json_that_continues_on_the_next_line
    {
      "chain" => [200, [1, 2, 3]], "safe" => [200, { "n" => 7 }], "operator" => [200, [1, 2]],
      "backslash" => [200, { "n" => 1, "m" => 2 }], "comma" => [201, { "made" => true }],
      "heredoc" => [200, { "from" => "heredoc" }], "plain" => [200, { "plain" => true }],
      "status" => [201, { "made" => 1 }], "in_block" => [200, { "block" => true }]
    }.each do |action, (status, body)|
      r = http("GET", "/json_forms/#{action}")
      assert_equal status, r.status, action
      assert_match "application/json", r.headers["content-type"], action
      assert_equal body, JSON.parse(r.body), action
    end
    r = http("GET", "/json_forms/in_block", headers: { "Accept" => "text/html" })
    assert_equal 202, r.status
    assert_equal({ "block" => "html" }, JSON.parse(r.body))
    main = BIN + ".main.rb" # what `rusp build` compiled: only the one-line forms are rewritten
    if File.exist?(main)
      src = File.read(main)
      assert_includes src, "rusp_render_json({ plain: true })"
      assert_includes src, "rusp_render_json_as({ made: 1 }, :created)"
      assert_includes src, "format.json { rusp_render_json({ block: true }) }"
      assert_includes src, "format.html { rusp_render_json_as({ block: \"html\" }, :accepted) }"
      %w[[3,\ 1,\ 2] @rows [1]\ + {\ n:\ 1\ }\ \\ {\ made:\ true\ }, <<~JSON].each do |e|
        refute_includes src, "rusp_render_json(#{e}", "rewrote a continued line: #{e}"
        assert_includes src, "render json: #{e}"
      end
    end
  end

  def test_index_json
    r = http("GET", "/posts")
    assert_equal 200, r.status
    assert_match "application/json", r.headers["content-type"]
    assert_kind_of Array, JSON.parse(r.body)
  end

  def test_show_and_after_action
    r = http("GET", "/posts/1")
    assert_equal 200, r.status
    assert_equal 1, JSON.parse(r.body)["id"]
    assert_equal "show", r.headers["x-rusp-action"]
  end

  def test_rescue_from_record_not_found
    r = http("GET", "/posts/999999")
    assert_equal 404, r.status
    assert_match "Couldn't find Post", JSON.parse(r.body)["error"]
  end

  def test_unknown_route_404
    assert_equal 404, http("GET", "/nope/nothing").status
  end

  def test_missing_action_404
    r = http("GET", "/posts/new")
    assert_equal 404, r.status
    assert_match "could not be found", r.body
  end

  def test_create_with_form_params_and_require
    r = http("POST", "/posts", body: "post%5Btitle%5D=Hello+there&post%5Bbody%5D=a%26b",
             headers: { "Content-Type" => "application/x-www-form-urlencoded" })
    assert_equal 201, r.status
    j = JSON.parse(r.body)
    assert_equal "Hello there", j["title"]
    assert_equal "a&b", j["body"]
    assert_equal "/posts/#{j["id"]}", r.headers["location"]
  end

  def test_create_with_json_body
    r = http("POST", "/posts", body: JSON.generate("post[title]" => "From JSON"),
             headers: { "Content-Type" => "application/json" })
    assert_equal 201, r.status
    assert_equal "From JSON", JSON.parse(r.body)["title"]
  end

  def test_parameter_missing_is_400
    r = http("POST", "/posts", body: "x=1", headers: { "Content-Type" => "application/x-www-form-urlencoded" })
    assert_equal 400, r.status
  end

  def test_update_patch_and_method_override
    id = JSON.parse(http("POST", "/posts", body: "post[title]=t", headers: { "Content-Type" => "application/x-www-form-urlencoded" }).body)["id"]
    r = http("PATCH", "/posts/#{id}", body: "post[title]=patched", headers: { "Content-Type" => "application/x-www-form-urlencoded" })
    assert_equal "patched", JSON.parse(r.body)["title"]
    r = http("POST", "/posts/#{id}", body: "_method=put&post[title]=put", headers: { "Content-Type" => "application/x-www-form-urlencoded" })
    assert_equal "put", JSON.parse(r.body)["title"]
  end

  def test_destroy_no_content
    id = JSON.parse(http("POST", "/posts", body: "post[title]=t", headers: { "Content-Type" => "application/x-www-form-urlencoded" }).body)["id"]
    r = http("DELETE", "/posts/#{id}")
    assert_equal 204, r.status
    assert_nil r.headers["content-length"]
  end

  def test_member_and_collection_routes
    assert_equal true, JSON.parse(http("POST", "/posts/1/publish").body)["published"]
    r = http("GET", "/posts/search?q=hello")
    assert_equal 200, r.status
    assert JSON.parse(r.body).all? { |p| p["title"].downcase.include?("hello") }
  end

  def test_nested_resources
    r = http("GET", "/posts/1/comments")
    assert_equal({ "post_id" => 1, "comments" => [] }, JSON.parse(r.body))
  end

  def test_namespace_and_before_action_halts
    assert_equal 401, http("GET", "/admin/stats").status
    r = http("GET", "/admin/stats", headers: { "Authorization" => "Bearer secret" })
    assert_equal 200, r.status
    assert JSON.parse(r.body)["posts"] >= 2
  end

  def test_around_action_wraps_the_chain
    r = http("GET", "/around")
    assert_equal 200, r.status
    assert_equal %w[first timed:in inner action], JSON.parse(r.body)["trail"]
    assert_equal "first,timed:in,inner,action,after,timed:out", r.headers["x-trail"]
  end

  def test_around_action_that_does_not_yield_halts
    r = http("GET", "/around/guarded")
    assert_equal 403, r.status
    assert_equal({ "halted" => true }, JSON.parse(r.body))
    # no inner, action or after; the outer around still finishes
    assert_equal "first,timed:in,timed:out", r.headers["x-trail"]
    r = http("GET", "/around/guarded?ok=1")
    assert_equal 200, r.status
    assert_equal "first,timed:in,inner,action,after,timed:out", r.headers["x-trail"]
  end

  def test_around_action_wraps_the_implicit_render
    r = http("GET", "/around/plain")
    assert_equal 204, r.status
    assert_equal "first,timed:in,inner,plain,after,timed:out", r.headers["x-trail"]
  end

  def test_subdomain_constraints_fall_through
    assert_equal "admin area (admin)", http("GET", "/where", headers: { "Host" => "admin.example.com" }).body
    assert_equal "public site", http("GET", "/where", headers: { "Host" => "www.example.com" }).body
    assert_equal "public site", http("GET", "/where").body
    # a dynamic route: subdomain and segment constraints together
    assert_equal "item 7 for admin", http("GET", "/items/7", headers: { "Host" => "admin.example.com" }).body
    assert_equal "public site", http("GET", "/items/abc", headers: { "Host" => "admin.example.com" }).body
    assert_equal "public site", http("GET", "/items/7", headers: { "Host" => "example.com" }).body
  end

  def test_lambda_constraint
    assert_equal "beta", http("GET", "/beta", headers: { "X-Beta" => "1" }).body
    assert_equal "public site", http("GET", "/beta").body
  end

  def test_header_based_api_versions
    assert_equal 1, JSON.parse(http("GET", "/items").body)["version"] # the default
    assert_equal 2, JSON.parse(http("GET", "/items", headers: { "X-API-Version" => "2" }).body)["version"]
    assert_equal 2, JSON.parse(http("GET", "/items", headers: { "Accept" => "application/vnd.blog.v2+json" }).body)["version"]
    assert_equal 2, JSON.parse(http("GET", "/items", headers: { "Accept" => "application/json; version=2" }).body)["version"]
    assert_equal 2, JSON.parse(http("GET", "/items?api_version=2").body)["version"]
    assert_equal 1, JSON.parse(http("GET", "/items", headers: { "X-API-Version" => "1" }).body)["version"]
    assert_equal 404, http("GET", "/items", headers: { "X-API-Version" => "9" }).status
  end

  def test_signed_urls
    url = http("GET", "/signed/link/5").body
    assert_match %r{\A/signed/5\?x=1&expires=\d+&signature=\h{64}\z}, url
    assert_equal "signed 5", http("GET", url).body
    assert_equal 403, http("GET", url.sub("/signed/5", "/signed/6")).status, "another id"
    assert_equal 403, http("GET", url.sub("x=1", "x=2")).status, "another parameter"
    assert_equal 403, http("GET", url.sub(/expires=\d+/) { |m| "expires=#{m[8..].to_i + 1000}" }).status, "a longer expiry"
    assert_equal 403, http("GET", "/signed/5?x=1").status, "no signature"
    # an expiry past 64 bits with a forged signature: refused, not a 500
    # (the expiry was read, and overflowed, before the signature was checked)
    assert_equal 403, http("GET", "/signed/5?x=1&expires=99999999999999999999&signature=#{"0" * 64}").status, "a huge expiry"
    expired = http("GET", "/signed/link/5?ttl=-5").body
    assert_equal 403, http("GET", expired).status, "expired"
  end

  def test_head_has_no_body
    r = http("HEAD", "/posts/1")
    assert_equal 200, r.status
    assert r.headers["content-length"].to_i > 0
  end

  def test_query_string_percent_decoding
    r = http("GET", "/posts/search?q=%48ello")
    assert_equal 200, r.status
    refute_empty JSON.parse(r.body)
  end
end

class HttpProtocolTest < Minitest::Test
  def test_keep_alive_many_requests_one_connection
    c = Client.new
    50.times { assert_equal 200, c.request("GET", "/posts/1").status }
    c.close
  end

  def test_pipelining_answers_in_order
    c = Client.new
    c.raw("GET /posts/1 HTTP/1.1\r\nHost: x\r\n\r\nGET /posts/2 HTTP/1.1\r\nHost: x\r\n\r\nGET /nope HTTP/1.1\r\nHost: x\r\n\r\n")
    assert_equal 1, JSON.parse(c.read_response.body)["id"]
    assert_equal 2, JSON.parse(c.read_response.body)["id"]
    assert_equal 404, c.read_response.status
    c.close
  end

  def test_request_split_across_packets
    c = Client.new
    c.raw("GET /posts/1 HT")
    sleep 0.05
    c.raw("TP/1.1\r\nHost: x\r\n")
    sleep 0.05
    c.raw("\r\n")
    assert_equal 200, c.read_response.status
    c.close
  end

  def test_chunked_request_body
    c = Client.new
    body = "post[title]=chunk"
    c.raw("POST /posts HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-www-form-urlencoded\r\nTransfer-Encoding: chunked\r\n\r\n" \
          "5\r\n#{body[0, 5]}\r\n#{(body.size - 5).to_s(16)}\r\n#{body[5..]}\r\n0\r\n\r\n")
    r = c.read_response
    assert_equal 201, r.status
    assert_equal "chunk", JSON.parse(r.body)["title"]
    c.close
  end

  def test_connection_close_is_honoured
    c = Client.new
    r = c.request("GET", "/posts/1", headers: { "Connection" => "close" })
    assert_equal "close", r.headers["connection"]
    assert c.eof?
  end

  def test_http_1_0_closes_by_default
    c = Client.new
    c.raw("GET /posts/1 HTTP/1.0\r\n\r\n")
    assert_equal 200, c.read_response.status
    assert c.eof?
  end

  def test_malformed_request_400_and_close
    c = Client.new
    c.raw("THIS IS NOT HTTP\r\n\r\n")
    assert_equal 400, c.read_response.status
    assert c.eof?
  end

  def test_unsupported_version_505
    c = Client.new
    c.raw("GET / HTTP/2.0\r\n\r\n")
    assert_equal 505, c.read_response.status
  end

  def test_smuggling_both_framings_rejected
    c = Client.new
    c.raw("POST /posts HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")
    assert_equal 400, c.read_response.status
  end

  def test_oversized_headers_431
    c = Client.new
    c.raw("GET / HTTP/1.1\r\nX-Big: #{"a" * 40_000}\r\n\r\n")
    assert_equal 431, c.read_response.status
  end

  # RFC 9112 3.2: an HTTP/1.1 request needs exactly one Host field.
  def test_missing_or_repeated_host_is_400
    c = Client.new
    c.raw("GET /posts/1 HTTP/1.1\r\nAccept: */*\r\n\r\n")
    assert_equal 400, c.read_response.status
    c2 = Client.new
    c2.raw("GET /posts/1 HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n")
    assert_equal 400, c2.read_response.status
  end

  def test_oversized_body_413
    c = Client.new
    c.raw("POST /posts HTTP/1.1\r\nHost: x\r\nContent-Length: 999999\r\n\r\n")
    assert_equal 413, c.read_response.status
  end

  def test_large_response_body_streams_correctly
    # Create enough posts that the index response is several hundred KB.
    big = "x" * 4000
    60.times { |i| http("POST", "/posts", body: "post[title]=bulk#{i}&post[body]=#{big}", headers: { "Content-Type" => "application/x-www-form-urlencoded" }) }
    r = http("GET", "/posts")
    assert_equal 200, r.status
    assert_equal r.headers["content-length"].to_i, r.body.bytesize
    JSON.parse(r.body)
  end
end

# Large bodies leave from their own bytes after the head (one writev), not
# copied into the output buffer: what follows them on the connection must
# still come after them, and a socket that stops taking bytes midway must
# get the rest of the body (then copied) in order.
class BodyApartTest < Minitest::Test
  def large_index
    big = "y" * 3000
    r = http("GET", "/posts")
    i = 0
    while r.body.bytesize < 80_000
      http("POST", "/posts", body: "post[title]=apart#{i}&post[body]=#{big}", headers: { "Content-Type" => "application/x-www-form-urlencoded" })
      i += 1
      r = http("GET", "/posts") if i % 10 == 0
    end
    http("GET", "/posts").body
  end

  def test_a_large_body_pipelined_between_small_ones
    whole = large_index
    c = Client.new
    c.raw("GET /posts/1 HTTP/1.1\r\nHost: x\r\n\r\nGET /posts HTTP/1.1\r\nHost: x\r\n\r\nGET /posts/2 HTTP/1.1\r\nHost: x\r\n\r\n" \
          "GET /posts HTTP/1.1\r\nHost: x\r\n\r\nGET /posts HTTP/1.1\r\nHost: x\r\n\r\n")
    assert_equal 1, JSON.parse(c.read_response.body)["id"]
    assert_equal whole, c.read_response.body
    assert_equal 2, JSON.parse(c.read_response.body)["id"]
    assert_equal whole, c.read_response.body, "two large bodies in a row"
    assert_equal whole, c.read_response.body
    c.close
  end

  def test_a_slow_reader_gets_every_large_body_whole_and_in_order
    whole = large_index
    s = Socket.new(:INET, :STREAM)
    s.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 4096) # (before connecting: the window stays small)
    s.connect(Socket.sockaddr_in(PORT, "127.0.0.1"))
    reqs = ("GET /posts HTTP/1.1\r\nHost: x\r\n\r\n" * 4) + "GET /posts/1 HTTP/1.1\r\nHost: x\r\n\r\n"
    s.write(reqs)
    sleep 0.5 # the server's write stops midway: the rest waits, copied
    buf = +"".b
    # reads slowly (1.5 KB at a time) and cuts one response off buf
    take = lambda do
      Timeout.timeout(20) do
        loop do
          if (i = buf.index("\r\n\r\n"))
            len = buf[0, i][/content-length: (\d+)/i, 1].to_i
            if buf.bytesize >= i + 4 + len
              body = buf.byteslice(i + 4, len)
              buf = buf.byteslice((i + 4 + len)..)
              return body
            end
          end
          buf << s.readpartial(1500)
          sleep 0.0005
        end
      end
    end
    4.times { |i| assert_equal whole.b, take.call, "large body #{i + 1}" }
    assert_equal 1, JSON.parse(take.call)["id"]
  ensure
    s&.close
  end
end

class FaultToleranceTest < Minitest::Test
  def test_exception_in_action_is_a_500_and_server_survives
    r = http("GET", "/boom")
    assert_equal 500, r.status
    assert_equal "Internal Server Error\n", r.body
    assert_equal 200, http("GET", "/posts/1").status
    assert_match "something went wrong", Server.log
  end

  def test_slowloris_client_is_dropped
    c = Client.new
    c.raw("GET / HTTP/1.1\r\nHost: x\r\n") # never finishes the headers
    sleep 3
    assert c.eof?, "a client that stalls mid-headers is disconnected"
    assert_equal 200, http("GET", "/posts/1").status
  end

  def test_many_concurrent_connections
    clients = 300.times.map { Client.new }
    threads = clients.each_slice(30).map do |group|
      Thread.new { group.each { |c| assert_equal 200, c.request("GET", "/posts/1").status } }
    end
    threads.each(&:join)
    clients.each(&:close)
  end

  def test_zz_killed_worker_is_restarted
    before = Server.workers(MASTER)
    assert_equal 1, before.size
    Process.kill("KILL", before.first)
    deadline = Time.now + 5
    until (now = Server.workers(MASTER)).size == 1 && !now.include?(before.first)
      flunk "worker was not restarted" if Time.now > deadline
      sleep 0.05
    end
    10.times { assert_equal 200, http("GET", "/posts/1").status }
    assert_match(/worker \d \(pid #{before.first}\) exited \(signal 9\); restarting/, Server.log)
  end
end

class SlowReaderTest < Minitest::Test
  # A client that pipelines, never reads its answers, and sends a byte now
  # and then: its queued output is cut off at the write timeout, however
  # often it writes.
  def test_a_trickling_non_reader_is_cut_off_at_the_write_timeout
    alt_port = PORT + 1001
    log = File.join(Dir.tmpdir, "rusp-slowreader-#{alt_port}.log")
    pid = Process.spawn({ "PORT" => alt_port.to_s, "RUSP_WORKERS" => "1", "RUSP_WRITE_TIMEOUT_MS" => "2000", "SECRET_KEY_BASE" => "i" * 64 }, [BIN, BIN], out: log, err: log)
    begin
      Timeout.timeout(5) do
        begin
          TCPSocket.new("127.0.0.1", alt_port).close
        rescue Errno::ECONNREFUSED
          sleep 0.05
          retry
        end
      end
      s = Socket.new(:INET, :STREAM)
      s.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 4096)
      s.connect(Socket.sockaddr_in(alt_port, "127.0.0.1"))
      # Far more answers than the socket buffers and MAX_PENDING_OUT hold.
      req = "GET / HTTP/1.1\r\nHost: x\r\n\r\n"
      begin
        Timeout.timeout(10) { 8.times { s.write(req * 2000) } }
      rescue Timeout::Error, Errno::EPIPE, Errno::ECONNRESET
        nil # the server stopped reading (backpressure): enough is queued
      end
      # Trickle a byte a second, as a client keeping the connection alive.
      cut = false
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0 < 12
        begin
          s.write_nonblock("X")
        rescue IO::WaitWritable
          nil
        rescue Errno::EPIPE, Errno::ECONNRESET
          cut = true
          break
        end
        sleep 1
      end
      unless cut
        # Closed by the server: reading drains what was sent, then EOF.
        cut = begin
          Timeout.timeout(10) { nil while s.readpartial(1 << 20) }
        rescue EOFError, Errno::ECONNRESET
          true
        rescue Timeout::Error
          false
        end
      end
      assert cut, "a non-reader that trickles bytes must be cut off at the write timeout"
    ensure
      s&.close rescue nil
      Process.kill("TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end
end

class GracefulShutdownTest < Minitest::Test
  def test_sigterm_drains_and_exits_zero
    alt_port = PORT + 1000
    log = File.join(Dir.tmpdir, "rusp-shutdown-#{alt_port}.log")
    pid = Process.spawn({ "PORT" => alt_port.to_s, "RUSP_WORKERS" => "1", "RUSP_THREADS" => "2", "SECRET_KEY_BASE" => "i" * 64 }, [BIN, BIN], out: log, err: log)
    Timeout.timeout(5) do
      begin
        TCPSocket.new("127.0.0.1", alt_port).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    s = TCPSocket.new("127.0.0.1", alt_port)
    s.write("GET /posts/1 HTTP/1.1\r\nHost: x\r\n\r\n")
    Process.kill("TERM", pid)
    _, status = Timeout.timeout(10) { Process.wait2(pid) }
    assert status.success?, "exit status #{status.inspect}"
    assert_match "shut down cleanly", File.read(log)
  end
end
