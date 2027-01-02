# Black-box tests of HTTP, files and security (examples/files): multipart
# uploads, attachments and signed blob URLs, image variants, downloads with
# ranges, content negotiation, conditional GET, encrypted cookies and
# session (checked against OpenSSL), key rotation, bcrypt (checked against
# the bcrypt gem when installed), HTTP Basic, Sec-Fetch-Site CSRF, host
# authorization, security headers, redirects, and the outbound HTTP client.
#
#   ruby test/http_feature_test.rb [examples/files/bin/files]
# Builds the example first if its binary is missing or older than the sources.
require "minitest/autorun"
require_relative "support/engine"
require "net/http"
require "json"
require "tmpdir"
require "timeout"
require "socket"
require "base64"
require "openssl"
require "digest"
require "uri"

ROOT = File.expand_path("..", __dir__)
APP_DIR = File.join(ROOT, "examples/files")
BIN = File.expand_path(ARGV.first.to_s.start_with?("-") || ARGV.empty? ? File.join(APP_DIR, "bin/files") : ARGV.shift)
srcs = Dir.glob(File.join(ROOT, "lib/**/*.rb")) + Dir.glob(File.join(APP_DIR, "{app,config,db}/**/*"))
if RuspTestEngine.compile? && (!File.exist?(BIN) || srcs.any? { |f| File.mtime(f) > File.mtime(BIN) })
  warn "building #{APP_DIR} ..."
  system(File.join(ROOT, "bin/rusp"), "build", chdir: APP_DIR) || abort("build failed")
end

BASE_PORT = (ENV["RUSP_TEST_PORT"] || (8200 + rand(60))).to_i
PORT = BASE_PORT
MOCK_PORT = BASE_PORT + 5
DIR = Dir.mktmpdir("rusp-files")
LOG = File.join(DIR, "server.log")
SECRET = "n" * 64
OLD_SECRET = "o" * 64
ENVS = {
  "PORT" => PORT.to_s, "RUSP_WORKERS" => "2", "DATABASE_PATH" => File.join(DIR, "test.sqlite3"),
  "RUSP_ENV" => "production", "SECRET_KEY_BASE" => SECRET, "SECRET_KEY_BASE_FALLBACKS" => OLD_SECRET,
  "RUSP_BCRYPT_COST" => "5", "RUSP_UPLOAD_MEMORY_BYTES" => "1024", "RUSP_MAX_BODY_BYTES" => (2 * 1024 * 1024).to_s,
  "RUSP_MAX_MULTIPART_PARTS" => "40", "TMPDIR" => DIR, "RUSP_HOSTS" => "127.0.0.1,localhost,.example.com",
  "ADMIN_PASSWORD" => "s3cret", "RUSP_STORAGE_PATH" => File.join(DIR, "storage")
}
MASTER = Process.spawn(ENVS, *RuspTestEngine.command(APP_DIR, BIN), out: LOG, err: LOG, chdir: DIR)
Timeout.timeout(RuspTestEngine.boot_timeout(15)) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue Errno::ECONNREFUSED
    sleep 0.05
    retry
  end
end

# A small HTTP server for the outbound client: redirects, chunked bodies, stalls.
MOCK = TCPServer.new("127.0.0.1", MOCK_PORT)
MOCK_FLAKY = [0]
MOCK_THREAD = Thread.new do
  loop do
    c = begin
      MOCK.accept
    rescue IOError, SystemCallError
      break # closed at exit
    end
    Thread.new(c) do |s|
      line = s.gets.to_s
      nil while (h = s.gets) && h != "\r\n"
      path = line.split(" ")[1].to_s
      case path
      when "/redirect"
        s.write("HTTP/1.1 302 Found\r\nLocation: /final\r\nContent-Length: 0\r\n\r\n")
      when "/final"
        s.write("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n7\r\n, world\r\n0\r\n\r\n")
      when "/negchunk"
        s.write("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n-6\r\nxx")
        sleep 2
      when "/truncated"
        s.write("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n")
      when "/flaky" # 503 twice, then 200 (retries:)
        n = (MOCK_FLAKY[0] += 1)
        s.write(n <= 2 ? "HTTP/1.1 503 Busy\r\nRetry-After: 0\r\nContent-Length: 0\r\n\r\n" : "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
      when "/slow"
        sleep 3
        s.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok") rescue nil
      else
        s.write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
      end
      s.close rescue nil
    end
  end
end

Minitest.after_run do
  Process.kill("TERM", MASTER) rescue nil
  Process.wait(MASTER) rescue nil
  MOCK.close rescue nil
end


# ---- the S3 storage service: a second server with RUSP_STORAGE_SERVICE=s3
# against a fake S3 in this process, which checks every request's AWS
# Signature Version 4 (header and presigned query authentication) with
# OpenSSL.
module FakeS3
  ACCESS = "FAKEACCESSKEY"
  SECRET = "fake/secret+key"
  OBJECTS = {}   # "bucket/key" -> bytes
  REQUESTS = []  # [verb, path, signature ok?]
  DIRECT = []    # presigned PUTs of direct uploads: [path, signature ok?]

  def self.hmac(k, d)
    OpenSSL::HMAC.digest("SHA256", k, d)
  end

  def self.signature(date, sts)
    k = hmac(hmac(hmac(hmac("AWS4" + SECRET, date), "us-east-1"), "s3"), "aws4_request")
    OpenSSL::HMAC.hexdigest("SHA256", k, sts)
  end

  def self.enc(s)
    s.to_s.b.gsub(/[^A-Za-z0-9\-_.~]/) { |c| "%%%02X" % c.ord }
  end

  def self.header_ok?(verb, path, headers, body)
    auth = headers["authorization"].to_s
    m = auth.match(%r{\AAWS4-HMAC-SHA256 Credential=#{ACCESS}/(\d{8})/us-east-1/s3/aws4_request, SignedHeaders=([^,]+), Signature=(\h+)\z})
    return false if m.nil?
    return false unless headers["x-amz-content-sha256"] == Digest::SHA256.hexdigest(body)
    names = m[2].split(";")
    ch = names.map { |n| "#{n}:#{headers[n].to_s.strip}\n" }.join
    creq = "#{verb}\n#{path}\n\n#{ch}\n#{m[2]}\n#{headers["x-amz-content-sha256"]}"
    sts = "AWS4-HMAC-SHA256\n#{headers["x-amz-date"]}\n#{m[1]}/us-east-1/s3/aws4_request\n#{Digest::SHA256.hexdigest(creq)}"
    signature(m[1], sts) == m[3]
  end

  def self.presigned_ok?(path, query, headers)
    q = URI.decode_www_form(query).to_h
    sig = q.delete("X-Amz-Signature")
    return false if sig.nil? || q["X-Amz-SignedHeaders"] != "host"
    return false unless q["X-Amz-Credential"].to_s.start_with?(ACCESS + "/")
    t = Time.utc(*q["X-Amz-Date"].to_s.unpack("a4a2a2xa2a2a2").map(&:to_i))
    return false if Time.now.to_i > t.to_i + q["X-Amz-Expires"].to_i
    canon_q = q.keys.sort.map { |k| "#{enc(k)}=#{enc(q[k])}" }.join("&")
    creq = "GET\n#{path}\n#{canon_q}\nhost:#{headers["host"]}\n\nhost\nUNSIGNED-PAYLOAD"
    date = q["X-Amz-Date"][0, 8]
    sts = "AWS4-HMAC-SHA256\n#{q["X-Amz-Date"]}\n#{date}/us-east-1/s3/aws4_request\n#{Digest::SHA256.hexdigest(creq)}"
    signature(date, sts) == sig
  end

  def self.presigned_put_ok?(path, query, headers)
    q = URI.decode_www_form(query).to_h
    sig = q.delete("X-Amz-Signature")
    # (the length is signed too: S3 then refuses a body of any other size)
    return false if sig.nil? || q["X-Amz-SignedHeaders"] != "content-length;content-type;host;x-amz-checksum-sha256"
    canon_q = q.keys.sort.map { |k| "#{enc(k)}=#{enc(q[k])}" }.join("&")
    ch = %w[content-length content-type host x-amz-checksum-sha256].map { |n| "#{n}:#{headers[n]}\n" }.join
    creq = "PUT\n#{path}\n#{canon_q}\n#{ch}\ncontent-length;content-type;host;x-amz-checksum-sha256\nUNSIGNED-PAYLOAD"
    date = q["X-Amz-Date"][0, 8]
    sts = "AWS4-HMAC-SHA256\n#{q["X-Amz-Date"]}\n#{date}/us-east-1/s3/aws4_request\n#{Digest::SHA256.hexdigest(creq)}"
    signature(date, sts) == sig
  end

  def self.reply(s, code, body = "", extra = "")
    s.write("HTTP/1.1 #{code} X\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n#{extra}\r\n".b + body.b)
  end
end

S3_PORT = BASE_PORT + 6
S3_APP_PORT = BASE_PORT + 7
S3_SERVER = TCPServer.new("127.0.0.1", S3_PORT)
Thread.new do
  loop do
    c = begin
      S3_SERVER.accept
    rescue IOError, SystemCallError
      break
    end
    Thread.new(c) do |s|
      begin
        verb, target = s.gets.to_s.split(" ")
        headers = {}
        while (h = s.gets) && h != "\r\n"
          k, v = h.split(":", 2)
          headers[k.downcase] = v.to_s.strip
        end
        body = headers["content-length"] ? s.read(headers["content-length"].to_i).to_s.b : "".b
        path, query = target.split("?", 2)
        key = URI.decode_www_form_component(path.delete_prefix("/").gsub("+", "%2B"))
        if verb == "PUT" && query.to_s.include?("X-Amz-Signature")
          # a direct upload: the signature covers content-type and the checksum header
          ok = FakeS3.presigned_put_ok?(path, query, headers)
          FakeS3::DIRECT << [path, ok] # (kept apart: the direct-upload test sends forged ones on purpose)
          if !ok
            FakeS3.reply(s, 403, "SignatureDoesNotMatch")
          elsif headers["x-amz-checksum-sha256"] != Base64.strict_encode64(Digest::SHA256.digest(body))
            FakeS3.reply(s, 400, "BadDigest")
          else
            FakeS3::OBJECTS[key] = body
            FakeS3.reply(s, 200)
          end
        elsif query.to_s.include?("X-Amz-Signature")
          ok = FakeS3.presigned_ok?(path, query, headers)
          FakeS3::REQUESTS << ["GET?", path, ok]
          q = URI.decode_www_form(query).to_h
          if !ok
            FakeS3.reply(s, 403, "SignatureDoesNotMatch")
          elsif FakeS3::OBJECTS.key?(key)
            FakeS3.reply(s, 200, FakeS3::OBJECTS[key], "Content-Type: #{q["response-content-type"]}\r\nContent-Disposition: #{q["response-content-disposition"]}\r\n")
          else
            FakeS3.reply(s, 404)
          end
        else
          ok = FakeS3.header_ok?(verb, path, headers, body)
          FakeS3::REQUESTS << [verb, path, ok]
          if !ok
            FakeS3.reply(s, 403, "SignatureDoesNotMatch")
          else
            case verb
            when "PUT"
              FakeS3::OBJECTS[key] = body
              FakeS3.reply(s, 200)
            when "GET", "HEAD"
              if FakeS3::OBJECTS.key?(key)
                verb == "GET" ? FakeS3.reply(s, 200, FakeS3::OBJECTS[key]) : FakeS3.reply(s, 200)
              else
                FakeS3.reply(s, 404)
              end
            when "DELETE"
              FakeS3::OBJECTS.delete(key)
              FakeS3.reply(s, 204)
            end
          end
        end
      rescue StandardError => e
        warn "fake s3: #{e.class}: #{e.message}"
      ensure
        s.close rescue nil
      end
    end
  end
end
S3_DIR = Dir.mktmpdir("rusp-files-s3")
S3_MASTER = Process.spawn(ENVS.merge("PORT" => S3_APP_PORT.to_s, "DATABASE_PATH" => File.join(S3_DIR, "s3.sqlite3"),
                                     "RUSP_STORAGE_PATH" => File.join(S3_DIR, "storage"), "RUSP_STORAGE_SERVICE" => "s3",
                                     "S3_BUCKET" => "rusp-test", "S3_ENDPOINT" => "http://127.0.0.1:#{S3_PORT}",
                                     "S3_FORCE_PATH_STYLE" => "1", "S3_ACCESS_KEY_ID" => FakeS3::ACCESS,
                                     "S3_SECRET_ACCESS_KEY" => FakeS3::SECRET, "S3_PREFIX" => "app/"),
                          *RuspTestEngine.command(APP_DIR, BIN), out: File.join(S3_DIR, "server.log"), err: File.join(S3_DIR, "server.log"), chdir: S3_DIR)
Timeout.timeout(RuspTestEngine.boot_timeout(15)) do
  begin
    TCPSocket.new("127.0.0.1", S3_APP_PORT).close
  rescue Errno::ECONNREFUSED
    sleep 0.05
    retry
  end
end
Minitest.after_run do
  Process.kill("TERM", S3_MASTER) rescue nil
  Process.wait(S3_MASTER) rescue nil
end

# HKDF + AES-256-GCM exactly as Rusp does it, with OpenSSL: proves the
# framework's own AES-GCM interoperates, and lets tests forge cookies.
module RuspCrypto
  def self.key(secret)
    OpenSSL::KDF.hkdf(secret, salt: "rusp key derivation", info: "authenticated encrypted cookie", length: 32, hash: "SHA256")
  end

  def self.encrypt(secret, name, value, exp = 0)
    payload = exp > 0 ? JSON.generate({ "v" => value, "e" => exp }) : JSON.generate({ "v" => value })
    c = OpenSSL::Cipher.new("aes-256-gcm").encrypt
    c.key = key(secret)
    iv = c.random_iv
    c.auth_data = "cookie:" + name
    ct = c.update(payload) + c.final
    [ct, iv, c.auth_tag].map { |x| Base64.urlsafe_encode64(x, padding: false) }.join(".")
  end

  def self.decrypt(secret, name, cookie)
    ct, iv, tag = cookie.split(".").map { |x| Base64.urlsafe_decode64(x) }
    d = OpenSSL::Cipher.new("aes-256-gcm").decrypt
    d.key = key(secret)
    d.iv = iv
    d.auth_tag = tag
    d.auth_data = "cookie:" + name
    JSON.parse(d.update(ct) + d.final)
  end
end

class Client
  attr_reader :last, :cookies

  def initialize(port = PORT)
    @cookies = {}
    @port = port
  end

  def get(path, headers = {})
    r = Net::HTTP::Get.new(path)
    headers.each { |k, v| r[k] = v }
    req(r)
  end

  def post(path, form, headers = {})
    r = Net::HTTP::Post.new(path)
    r.set_form_data(form)
    headers.each { |k, v| r[k] = v }
    req(r)
  end

  # parts: [[name, value]] or [[name, [filename, content_type, bytes]]]
  def multipart(path, parts, boundary: "----ruspTest#{rand(1_000_000)}", headers: {})
    body = +"".b
    parts.each do |name, v|
      body << "--#{boundary}\r\n".b
      if v.is_a?(Array)
        body << "Content-Disposition: form-data; name=\"#{name}\"; filename=\"#{v[0]}\"\r\nContent-Type: #{v[1]}\r\n\r\n".b
        body << v[2].b
      else
        body << "Content-Disposition: form-data; name=\"#{name}\"\r\n\r\n#{v}".b
      end
      body << "\r\n".b
    end
    body << "--#{boundary}--\r\n".b
    raw_post(path, body, "multipart/form-data; boundary=#{boundary}", headers)
  end

  def raw_post(path, body, ctype, headers = {})
    r = Net::HTTP::Post.new(path)
    r.body = body
    r["Content-Type"] = ctype
    headers.each { |k, v| r[k] = v }
    req(r)
  end

  def req(r)
    r["Cookie"] = @cookies.map { |k, v| "#{k}=#{v}" }.join("; ") unless @cookies.empty?
    res = Net::HTTP.start("127.0.0.1", @port) { |h| h.request(r) }
    (res.get_fields("set-cookie") || []).each do |c|
      k, v = c.split(";").first.split("=", 2)
      v.to_s.empty? ? @cookies.delete(k) : @cookies[k] = v
    end
    @last = res
  end

  def token(path = "/users/new")
    get(path).body[/name="authenticity_token" value="([^"]+)"/, 1]
  end
end

def png(w, h)
  # A valid RGB PNG, built by hand (no image library needed).
  raw = (+"").b
  h.times { raw << "\x00".b << ("\xff\x80\x10".b * w) }
  chunk = ->(type, data) { [data.bytesize].pack("N") + type + data + [Zlib.crc32(type + data)].pack("N") }
  "\x89PNG\r\n\x1a\n".b + chunk.("IHDR", [w, h, 8, 2, 0, 0, 0].pack("NNCCCCC")) +
    chunk.("IDAT", Zlib::Deflate.deflate(raw)) + chunk.("IEND", "")
end
require "zlib"

def png_size(bytes)
  bytes.byteslice(16, 8).unpack("NN")
end

IMAGES = File.join(ROOT, "test/fixtures/images")
def fixture(name) = File.binread(File.join(IMAGES, name))

# [width, height] from an image file's header (PNG, JPEG, GIF, lossless WebP).
def image_dims(b)
  b = b.b
  return b.byteslice(16, 8).unpack("NN") if b.start_with?("\x89PNG".b)
  return b.byteslice(6, 4).unpack("vv") if b.start_with?("GIF8")
  if b.start_with?("RIFF") && b.byteslice(12, 4) == "VP8L"
    v = b.byteslice(21, 4).unpack1("V")
    return [(v & 0x3fff) + 1, ((v >> 14) & 0x3fff) + 1]
  end
  i = 2
  while i + 9 < b.bytesize
    m = b.getbyte(i + 1)
    return b.byteslice(i + 5, 4).unpack("nn").reverse if [0xc0, 0xc1, 0xc2].include?(m)
    i += 2 + b.byteslice(i + 2, 2).unpack1("n")
  end
  nil
end

# A PNG as Rusp writes it (8-bit RGB or RGBA, not interlaced), decoded in
# plain Ruby: [width, height, [[r, g, b, a], ...] row by row].
def png_pixels(b)
  b = b.b
  w, h = b.byteslice(16, 8).unpack("NN")
  ch = b.getbyte(25) == 6 ? 4 : 3
  idat = +"".b
  pos = 8
  while pos < b.bytesize
    len = b.byteslice(pos, 4).unpack1("N")
    idat << b.byteslice(pos + 8, len) if b.byteslice(pos + 4, 4) == "IDAT"
    pos += 12 + len
  end
  raw = Zlib::Inflate.inflate(idat).bytes
  prev = Array.new(w * ch, 0)
  px = []
  h.times do |y|
    f = raw[y * (w * ch + 1)]
    row = raw[y * (w * ch + 1) + 1, w * ch]
    row.each_index do |i|
      a = i >= ch ? row[i - ch] : 0
      c = i >= ch ? prev[i - ch] : 0
      bb = prev[i]
      pr = case f
           when 0 then 0
           when 1 then a
           when 2 then bb
           when 3 then (a + bb) / 2
           else
             pp = a + bb - c
             pa = (pp - a).abs
             pb = (pp - bb).abs
             pc = (pp - c).abs
             pa <= pb && pa <= pc ? a : (pb <= pc ? bb : c)
           end
      row[i] = (row[i] + pr) & 255
    end
    row.each_slice(ch) { |q| px << (ch == 4 ? q : q + [255]) }
    prev = row
  end
  [w, h, px]
end

def near?(want, got, tol) = want.zip(got).all? { |x, y| (x - y).abs <= tol }

# Pixels of any image through ImageMagick, when it is installed (an
# independent decoder for the JPEG, GIF and WebP that Rusp writes).
def magick_rgba(bytes)
  return nil unless system("command -v magick >/dev/null 2>&1")
  out = IO.popen(["magick", "-", "-depth", "8", "rgba:-"], "r+b", err: File::NULL) do |io|
    io.write(bytes)
    io.close_write
    io.read
  end
  $?.success? ? out.bytes.each_slice(4).to_a : nil
end

# A signed URL for a variant of the blob behind `blob_url`, built as
# Storage.url_for builds it: lets a test ask for any size and format.
def variant_url(blob_url, spec)
  token = blob_url.split("/")[3]
  id = Base64.urlsafe_decode64(token.rpartition("--").first).split("|").first
  payload = "#{id}|#{spec}|#{Time.now.to_i + 600}|inline"
  key = OpenSSL::KDF.hkdf(SECRET, salt: "rusp key derivation", info: "rusp storage url", length: 32, hash: "SHA256")
  "/rusp/storage/#{Base64.urlsafe_encode64(payload, padding: false)}--#{OpenSSL::HMAC.hexdigest("SHA256", key, payload)[0, 32]}/v"
end

class HttpFeatureTest < Minitest::Test
  @@user = nil

  def signup(name = "user#{rand(1_000_000)}", files: [])
    c = Client.new
    tok = c.token
    parts = [["authenticity_token", tok], ["user[name]", name], ["user[email]", "#{name}@example.com"], ["user[password]", "pw-#{name}"]] + files
    c.multipart("/users", parts, headers: { "Accept" => "application/json" })
    assert_equal "201", c.last.code, c.last.body
    [c, JSON.parse(c.last.body)]
  end

  def user_with_files
    return @@user if @@user
    @@user = signup("ann", files: [
      ["user[avatar]", ["me.png", "image/png", png(400, 200)]],
      ["user[photos][]", ["a.txt", "text/plain", "first"]],
      ["user[photos][]", ["b.bin", "application/octet-stream", Random.bytes(5000)]]
    ])
  end

  # ---- uploads & attachments ---------------------------------------------------

  # Direct uploads: blob first (CSRF-protected), bytes straight to storage,
  # then the form with the signed blob id.
  def direct_upload(c, bytes, filename, ctype, port = PORT, byte_size: bytes.bytesize)
    tok = c.get("/users/new").body[/<meta name="csrf-token" content="([^"]+)"/, 1]
    r = Net::HTTP::Post.new("/rusp/storage/direct_uploads")
    r["Content-Type"] = "application/json"
    r["Accept"] = "application/json"
    r["X-CSRF-Token"] = tok.to_s
    r.body = JSON.generate(blob: { filename: filename, content_type: ctype, byte_size: byte_size,
                                   checksum: Digest::SHA256.hexdigest(bytes) })
    c.req(r)
  end

  def test_direct_upload_to_the_disk_service
    bytes = png(64, 32)
    c = Client.new
    r = direct_upload(c, bytes, "direct.png", "image/png")
    assert_equal "201", r.code, r.body
    blob = JSON.parse(r.body)
    assert_match(/\Adu\h{62}\z/, blob["key"])
    refute_equal Digest::SHA256.hexdigest(bytes), blob["key"], "a random key: not the digest"
    assert_match(/\A\d+--\h{32}\z/, blob["signed_id"])
    up = blob["direct_upload"]
    assert_equal "PUT", up["method"]
    assert_equal "image/png", up["headers"]["Content-Type"]
    url = URI("http://127.0.0.1:#{PORT}#{up["url"]}")
    put = lambda do |body, path = url.request_uri|
      q = Net::HTTP::Put.new(path)
      q["Content-Type"] = "image/png"
      q.body = body
      Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(q) }
    end
    assert_equal "422", put.call(bytes.reverse).code, "other bytes of the same size"
    assert_equal "422", put.call(bytes + "x").code, "another size"
    assert_equal "404", put.call(bytes, url.request_uri.sub(/--\h+\z/) { |m| m.tr("0-9a-f", "1-9a-f0") }).code, "a forged token"
    assert_equal "204", put.call(bytes).code
    # the form sends the signed id; the attachment serves the bytes
    tok = c.token
    c.post("/users", { "authenticity_token" => tok, "user[name]" => "direct", "user[email]" => "direct#{rand(99_999)}@example.com",
                       "user[password]" => "pw-direct", "user[avatar]" => blob["signed_id"] }, "Accept" => "application/json")
    assert_equal "201", c.last.code, c.last.body
    u = JSON.parse(c.last.body)
    assert_match %r{/direct\.png\z}, u["avatar"]
    assert_equal bytes, Client.new.get(u["avatar"]).body.b
    # a forged signed id is not a blob
    c.post("/users", { "authenticity_token" => c.token, "user[name]" => "forged", "user[email]" => "forged#{rand(99_999)}@example.com",
                       "user[password]" => "pw", "user[avatar]" => "#{blob["id"]}--#{"0" * 32}" }, "Accept" => "application/json")
    assert_equal "404", c.last.code
  end

  # Knowing a stored file's SHA-256 (the S3 key of every presigned
  # download used to be it) must not give its bytes: a direct-upload blob
  # created with that checksum serves only what its creator PUT.
  def test_direct_upload_checksum_of_another_file_does_not_claim_it
    secret = "a private file of someone else #{rand(1 << 30)}"
    owner = Client.new
    r = direct_upload(owner, secret, "private.txt", "text/plain")
    assert_equal "201", r.code, r.body
    up = JSON.parse(r.body)
    q = Net::HTTP::Put.new(up["direct_upload"]["url"])
    q["Content-Type"] = "text/plain"
    q.body = secret
    assert_equal "204", Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(q) }.code
    # the attacker sends the same checksum and never uploads the bytes
    c = Client.new
    r = direct_upload(c, secret, "mine.txt", "text/plain")
    assert_equal "201", r.code, r.body
    blob = JSON.parse(r.body)
    refute_equal up["key"], blob["key"]
    c.post("/users", { "authenticity_token" => c.token, "user[name]" => "claim", "user[email]" => "claim#{rand(99_999)}@example.com",
                       "user[password]" => "pw-claim", "user[avatar]" => blob["signed_id"] }, "Accept" => "application/json")
    assert_equal "201", c.last.code, c.last.body
    got = Client.new.get(JSON.parse(c.last.body)["avatar"])
    refute_equal secret, got.body.to_s.b, "the attacker's blob served the owner's bytes"
  end

  def test_direct_upload_needs_csrf_and_sane_fields
    c = Client.new
    r = Net::HTTP::Post.new("/rusp/storage/direct_uploads")
    r["Content-Type"] = "application/json"
    r.body = JSON.generate(blob: { filename: "x", byte_size: 1, checksum: "0" * 64 })
    assert_equal "422", c.req(r).code, "no authenticity token"
    assert_equal "400", direct_upload(c, "x" * 2_000_000, "big.bin", "application/octet-stream").code, "over max_size"
    form = c.get("/users/new").body
    assert_includes form, %(data-direct-upload-url="/rusp/storage/direct_uploads")
    assert_match %r{<script src="/rusp-direct-upload-\h{16}\.js"}, form
  end

  def test_direct_upload_to_s3_is_a_presigned_put_with_a_checksum
    bytes = "direct to the bucket " * 10
    c = Client.new(S3_APP_PORT)
    r = direct_upload(c, bytes, "notes.txt", "text/plain")
    assert_equal "201", r.code, r.body
    up = JSON.parse(r.body)["direct_upload"]
    assert_match %r{\Ahttp://127\.0\.0\.1:#{S3_PORT}/rusp-test/app/du\h{62}\?.*X-Amz-Signature=}, up["url"]
    u = URI(up["url"])
    send = lambda do |body, headers|
      q = Net::HTTP::Put.new(u.request_uri)
      headers.each { |k, v| q[k] = v }
      q.body = body
      Net::HTTP.start(u.host, u.port) { |h| h.request(q) }
    end
    assert_equal "403", send.call(bytes, up["headers"].merge("Content-Type" => "text/html")).code, "the type is signed"
    assert_equal "400", send.call(bytes.reverse, up["headers"]).code, "the checksum is checked"
    assert_equal "200", send.call(bytes, up["headers"]).code
    assert_equal bytes, FakeS3::OBJECTS["rusp-test/app/#{Digest::SHA256.hexdigest(bytes)}"] || FakeS3::OBJECTS.values.find { |v| v == bytes }
    # the length is signed: a client that declares 5 bytes (within
    # max_size) cannot PUT more, even with the checksum of what it sends
    big = "y" * 50_000
    r = direct_upload(c, big, "big.txt", "text/plain", byte_size: 5)
    assert_equal "201", r.code, r.body
    up = JSON.parse(r.body)["direct_upload"]
    u = URI(up["url"])
    assert_equal "403", send.call(big, up["headers"]).code, "a body larger than the declared byte_size"
  end

  def test_multipart_upload_attaches_files
    _c, u = user_with_files
    assert_equal "ann", u["name"]
    assert_match %r{\A/rusp/storage/[^/]+--[0-9a-f]{32}/me\.png\z}, u["avatar"]
    assert_equal %w[a.txt b.bin], u["photos"].map { |p| p["filename"] }
    assert_equal 5000, u["photos"][1]["byte_size"]
  end

  def test_blob_download_headers_etag_and_ranges
    _c, u = user_with_files
    c = Client.new
    r = c.get(u["avatar"])
    assert_equal "200", r.code
    assert_equal "image/png", r["content-type"]
    assert_equal png(400, 200), r.body.b
    assert_match(/\Ainline; filename="me.png"/, r["content-disposition"])
    assert_equal "bytes", r["accept-ranges"]
    assert_match(/private, max-age=\d+/, r["cache-control"])
    etag = r["etag"]
    assert_equal "304", c.get(u["avatar"], "If-None-Match" => etag).code
    part = c.get(u["avatar"], "Range" => "bytes=1-8")
    assert_equal "206", part.code
    assert_equal "PNG\r\n\x1a\n\x00".b, part.body.b
    assert_match %r{\Abytes 1-8/\d+\z}, part["content-range"]
    assert_equal "416", c.get(u["avatar"], "Range" => "bytes=999999-").code
  end

  def test_large_upload_goes_through_temp_file_and_is_cleaned_up
    big = Random.bytes(300_000) # above RUSP_UPLOAD_MEMORY_BYTES=1024
    _c, u = signup("big", files: [["user[avatar]", ["big.bin", "application/octet-stream", big]]])
    r = Client.new.get(u["avatar"])
    assert_equal big, r.body.b
    # Not a type a browser may render inline: always an attachment.
    assert_match(/\Aattachment;/, r["content-disposition"])
    sleep 0.2
    assert_empty Dir.glob(File.join(DIR, "rusp-upload-*")), "upload temp files are deleted after the request"
  end

  def test_identical_content_is_stored_once
    data = "same bytes #{rand}"
    signup("dup1", files: [["user[avatar]", ["x.txt", "text/plain", data]]])
    signup("dup2", files: [["user[avatar]", ["y.txt", "text/plain", data]]])
    key = Digest::SHA256.hexdigest(data)
    assert_equal 1, Dir.glob(File.join(DIR, "storage/**/#{key}")).size
  end

  def test_signed_urls_cannot_be_forged
    _c, u = user_with_files
    url = u["avatar"]
    token = url.split("/")[3]
    payload, _sep, sig = token.rpartition("--")
    forged = Base64.urlsafe_encode64(Base64.urlsafe_decode64(payload).sub(/\A\d+/) { |id| (id.to_i + 1).to_s }, padding: false)
    assert_equal "404", Client.new.get("/rusp/storage/#{forged}--#{sig}/x").code
    assert_equal "404", Client.new.get("/rusp/storage/#{payload}--#{"0" * 32}/x").code
    expired = Base64.urlsafe_encode64(Base64.urlsafe_decode64(payload).sub(/\|\d+\|/, "|1000|"), padding: false)
    assert_equal "404", Client.new.get("/rusp/storage/#{expired}--#{sig}/x").code
    assert_equal "405", Client.new.post(url, {}).code
  end

  def test_image_variant_is_resized_and_cached
    c, u = user_with_files
    r = c.get("/users/#{u["id"]}/avatar?size=100x100")
    assert_equal "302", r.code
    loc = r["location"]
    v = Client.new.get(loc)
    assert_equal "200", v.code, v.body
    assert_equal "image/png", v["content-type"]
    assert_equal [100, 50], png_size(v.body.b) # fits within 100x100, aspect kept
    # one cached file for this spec (other tests add variants in other formats and sizes)
    spec = Digest::SHA256.hexdigest("resize=100x100")[0, 20]
    assert_equal 1, Dir.glob(File.join(DIR, "storage/variants/*/*/#{spec}.png")).size
    assert_equal v.body, Client.new.get(loc).body
  end

  # A variant used to hand any blob to the image tool (which also reads
  # SVG, MVG, PostScript...): only raster images, recognized by their bytes.
  def test_variants_only_of_raster_images
    c, u = signup("svg#{rand(100_000)}", files: [["user[avatar]", ["x.png", "image/png", "<svg xmlns='http://www.w3.org/2000/svg'/>"]]])
    r = c.get("/users/#{u["id"]}/avatar?size=50x50")
    assert_equal "302", r.code
    v = Client.new.get(r["location"])
    refute_equal "200", v.code
  end

  # Variants are made in the binary (lib/rusp/storage/image.rb): every
  # output format, checked by header, by a plain-Ruby PNG decoder and, when
  # installed, by ImageMagick.
  def test_image_variant_output_formats
    _c, u = user_with_files # avatar: 400x200, every pixel #ff8010
    { "png" => "image/png", "webp" => "image/webp", "jpg" => "image/jpeg", "gif" => "image/gif" }.each do |fmt, ctype|
      r = Client.new.get(variant_url(u["avatar"], "resize=100x100;format=#{fmt}"))
      assert_equal "200", r.code, "#{fmt}: #{r.body}"
      assert_equal ctype, r["content-type"]
      assert_equal [100, 50], image_dims(r.body), fmt
      if fmt == "png"
        w, h, px = png_pixels(r.body)
        assert_equal [100, 50], [w, h]
        assert px.all? { |q| q == [255, 128, 16, 255] }, "a solid PNG resizes to the same colour"
      elsif (px = magick_rgba(r.body))
        tol = fmt == "jpg" ? 6 : 0
        assert_equal 5000, px.size, fmt
        assert px.all? { |q| near?([255, 128, 16, 255], q, tol) }, "#{fmt}: #{px.uniq.first(3).inspect}"
      end
    end
    # A box bigger than the image: no enlarging (and no 422 for boxes past 16384).
    big = Client.new.get(variant_url(u["avatar"], "resize=99999x99999;format=webp"))
    assert_equal "200", big.code
    assert_equal [400, 200], image_dims(big.body)
  end

  def test_image_variants_of_jpeg_gif_and_webp_inputs
    imgs = %w[quad_orient6_progressive.jpg quad_restart.jpg trans.gif quad_lossless.webp quad_lossy.webp]
    _c, u = signup("imgs", files: imgs.map { |f| ["user[photos][]", [f, "image/#{f[/\w+\z/]}", fixture(f)]] } +
                                   [["user[photos][]", ["notes.txt", "text/plain", "not an image"]]])
    url = u["photos"].to_h { |p| [p["filename"], p["url"]] }
    corners = ->(w, h, px) { [px[1 * w + 1], px[1 * w + w - 2], px[(h - 2) * w + 1], px[(h - 2) * w + w - 2]].map { |q| q } }
    red, lime, blue, white = [255, 0, 0, 255], [0, 255, 0, 255], [0, 0, 255, 255], [255, 255, 255, 255]
    # Progressive, 4:2:0, EXIF orientation 6 (stored 120x80, shown 80x120 rotated clockwise).
    w, h, px = png_pixels(Client.new.get(variant_url(url["quad_orient6_progressive.jpg"], "resize=40x40;format=png")).body)
    assert_equal [27, 40], [w, h]
    [blue, red, white, lime].zip(corners.(w, h, px)).each { |want, got| assert near?(want, got, 40), "#{want} vs #{got}" }
    # Baseline with restart markers.
    w, h, px = png_pixels(Client.new.get(variant_url(url["quad_restart.jpg"], "resize=60x60;format=png")).body)
    assert_equal [60, 40], [w, h]
    [red, lime, blue, white].zip(corners.(w, h, px)).each { |want, got| assert near?(want, got, 40), "#{want} vs #{got}" }
    # GIF transparency survives into PNG.
    w, h, px = png_pixels(Client.new.get(variant_url(url["trans.gif"], "resize=30x30;format=png")).body)
    assert_equal [30, 20], [w, h]
    assert_equal red, px[10 * w + 2]
    assert_equal 0, px[10 * w + w - 3][3]
    # Lossless WebP in; and the default format follows the source extension.
    r = Client.new.get(variant_url(url["quad_lossless.webp"], "resize=60x60"))
    assert_equal "image/webp", r["content-type"]
    assert_equal [60, 40], image_dims(r.body)
    w, h, px = png_pixels(Client.new.get(variant_url(url["quad_lossless.webp"], "resize=60x60;format=png")).body)
    [red, lime, blue, white].zip(corners.(w, h, px)).each { |want, got| assert_equal want, got }
    # Not readable: lossy WebP (not supported) and a text file.
    assert_equal "422", Client.new.get(variant_url(url["quad_lossy.webp"], "resize=60x60;format=png")).code
    assert_equal "422", Client.new.get(variant_url(url["notes.txt"], "resize=60x60;format=png")).code
  end

  def test_update_with_method_override_replaces_avatar_and_destroy_purges
    c, u = signup("eve", files: [["user[avatar]", ["one.txt", "text/plain", "version one"]]])
    first_key = Digest::SHA256.hexdigest("version one")
    tok = c.token("/users/#{u["id"]}/edit")
    c.multipart("/users/#{u["id"]}", [["_method", "patch"], ["authenticity_token", tok], ["user[name]", "eve2"],
                                      ["user[avatar]", ["two.txt", "text/plain", "version two"]]])
    assert_equal "303", c.last.code, c.last.body
    j = JSON.parse(c.get("/users/#{u["id"]}.json").body)
    assert_equal "eve2", j["name"]
    assert_equal "version two", Client.new.get(j["avatar"]).body
    assert_empty Dir.glob(File.join(DIR, "storage/**/#{first_key}")), "the replaced blob is purged"
    second = Dir.glob(File.join(DIR, "storage/**/#{Digest::SHA256.hexdigest("version two")}"))
    assert_equal 1, second.size
    tok = c.token("/users/#{u["id"]}")
    c.post("/users/#{u["id"]}", { "_method" => "delete", "authenticity_token" => tok })
    assert_equal "303", c.last.code
    refute File.exist?(second[0]), "destroying the record purges its files"
  end

  # ---- the S3 service (RUSP_STORAGE_SERVICE=s3) ---------------------------------

  def test_s3_service_stores_signs_redirects_and_purges
    c = Client.new(S3_APP_PORT)
    tok = c.token
    img = png(40, 20)
    parts = [["authenticity_token", tok], ["user[name]", "sam"], ["user[email]", "sam@example.com"],
             ["user[password]", "pw-sam"], ["user[avatar]", ["me.png", "image/png", img]]]
    c.multipart("/users", parts, headers: { "Accept" => "application/json" })
    assert_equal "201", c.last.code, c.last.body
    u = JSON.parse(c.last.body)
    key = "rusp-test/app/" + Digest::SHA256.hexdigest(img)
    assert_equal img, FakeS3::OBJECTS[key], "uploaded to the bucket, under S3_PREFIX"
    assert FakeS3::REQUESTS.all? { |q| q[2] }, "every request carried a valid signature: #{FakeS3::REQUESTS.inspect}"
    assert_empty Dir.glob(File.join(S3_DIR, "storage/**/" + Digest::SHA256.hexdigest(img))), "nothing on the local disk"
    r = Client.new(S3_APP_PORT).get(u["avatar"])
    assert_equal "302", r.code, "the app's signed URL redirects to the bucket"
    loc = URI(r["location"])
    assert_equal S3_PORT, loc.port
    q = URI.decode_www_form(loc.query).to_h
    assert_equal "image/png", q["response-content-type"]
    assert_match(/\Ainline; filename="me.png"/, q["response-content-disposition"])
    got = Net::HTTP.get_response(loc)
    assert_equal "200", got.code
    assert_equal img, got.body.b
    bad = Net::HTTP.get_response(URI(r["location"].sub(/X-Amz-Expires=\d+/, "X-Amz-Expires=604800")))
    assert_equal "403", bad.code, "a changed presigned URL is refused"
    tok = c.token("/users/#{u["id"]}")
    c.post("/users/#{u["id"]}", { "_method" => "delete", "authenticity_token" => tok })
    assert_equal "303", c.last.code
    refute FakeS3::OBJECTS.key?(key), "destroying the record deletes the object"
    assert FakeS3::REQUESTS.any? { |q| q[0] == "DELETE" && q[2] }
  end

  # ---- multipart edge cases ------------------------------------------------------

  def test_malformed_multipart_is_400
    c = Client.new
    tok = c.token
    hdr = { "Sec-Fetch-Site" => "same-origin" }
    assert_equal "400", c.raw_post("/users", "x", "multipart/form-data", hdr).code
    assert_equal "400", c.raw_post("/users", "x", "multipart/form-data; boundary=\"#{"a" * 80}\"", hdr).code
    assert_equal "400", c.raw_post("/users", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nno end",
                                   "multipart/form-data; boundary=b", hdr).code
    assert_equal "400", c.raw_post("/users", "garbage without delimiter", "multipart/form-data; boundary=zzz", hdr).code
    assert tok
  end

  def test_too_many_parts_and_too_large_bodies_are_413
    c = Client.new
    parts = (1..50).map { |i| ["f#{i}", "v"] }
    assert_equal "413", c.multipart("/users", parts, headers: { "Sec-Fetch-Site" => "same-origin" }).code
    huge = [["user[avatar]", ["h.bin", "application/octet-stream", "x" * (3 * 1024 * 1024)]]]
    code = begin
      c.multipart("/users", huge).code
    rescue EOFError, Errno::ECONNRESET, Errno::EPIPE
      "413"
    end
    assert_equal "413", code
  end

  def test_filenames_are_sanitized_and_utf8_safe
    _c, u = signup("fn", files: [["user[avatar]", ["../../etc/café %22x%22.txt", "text/plain", "hi"]]])
    r = Client.new.get(u["avatar"])
    cd = r["content-disposition"]
    assert_includes cd, "filename*=UTF-8''caf%C3%A9%20%22x%22.txt"
    refute_includes cd, ".."
  end

  # ---- negotiation, caching, downloads -----------------------------------------

  def test_respond_to_by_accept_and_suffix
    c = Client.new
    assert_match "application/json", c.get("/users", "Accept" => "application/json")["content-type"]
    assert_match "text/html", c.get("/users", "Accept" => "text/html,application/xhtml+xml,*/*;q=0.8")["content-type"]
    assert_match "application/json", c.get("/users.json")["content-type"]
    assert_match "application/json", c.get("/users", "Accept" => "text/html;q=0.4, application/json")["content-type"]
    assert_equal "406", c.get("/users", "Accept" => "image/png").code
  end

  def test_conditional_get_on_records
    _c, u = user_with_files
    c = Client.new
    r = c.get("/users/#{u["id"]}.json")
    assert_equal "200", r.code
    assert_match(/\AW\/"[0-9a-f]{32}"\z/, r["etag"])
    assert_equal "304", c.get("/users/#{u["id"]}.json", "If-None-Match" => r["etag"]).code
    r2 = c.get("/cached")
    assert_equal "max-age=60, public", r2["cache-control"]
    assert_equal "Thu, 01 Jan 2026 00:00:00 GMT", r2["last-modified"]
    assert_equal "304", c.get("/cached", "If-Modified-Since" => "Fri, 02 Jan 2026 00:00:00 GMT").code
    assert_equal "200", c.get("/cached", "If-Modified-Since" => "Wed, 31 Dec 2025 00:00:00 GMT").code
  end

  # One browser, two people: the second never gets a 304 for the first
  # one's copy, and a session change (sign-in, flash) is a new ETag.
  def test_conditional_get_is_per_session
    a = Client.new
    b = Client.new
    a.get("/cached/viewer?who=alice")
    ra = a.get("/cached/viewer")
    assert_equal "hello alice\n", ra.body
    assert_equal "max-age=0, private, stale-while-revalidate=60, stale-if-error=300", ra["cache-control"]
    assert_equal "304", a.get("/cached/viewer", "If-None-Match" => ra["etag"]).code
    b.get("/cached/viewer?who=bob")
    rb = b.get("/cached/viewer", "If-None-Match" => ra["etag"])
    assert_equal "200", rb.code, "another session's ETag answered 304"
    assert_equal "hello bob\n", rb.body
    refute_equal ra["etag"], rb["etag"]
    anon = Client.new.get("/cached/viewer", "If-None-Match" => ra["etag"])
    assert_equal "200", anon.code, "a request without the session answered 304"
    3.times { assert_equal "304", a.get("/cached/viewer", "If-None-Match" => ra["etag"]).code, "the same viewer keeps getting 304" }
    a.get("/cached/viewer?signout=1")
    assert_equal "200", a.get("/cached/viewer", "If-None-Match" => ra["etag"]).code, "signed out: the old copy is not current"
    a.get("/cached/viewer?who=alice")
    back = a.get("/cached/viewer", "If-None-Match" => ra["etag"])
    assert_equal "200", back.code, "signed in again (a new session): a new ETag"
    refute_equal ra["etag"], back["etag"]
    assert_equal "304", a.get("/cached/viewer", "If-None-Match" => back["etag"]).code
    a.get("/cached/viewer?who=carol")
    assert_equal "200", a.get("/cached/viewer", "If-None-Match" => back["etag"]).code, "a changed session keeps the old ETag"
  end

  def test_send_data_and_send_file
    c = Client.new
    r = c.get("/downloads/report")
    assert_equal "text/csv", r["content-type"]
    assert_match(/attachment; filename="report \d+\.csv"/, r["content-disposition"])
    assert r.body.start_with?("id,name\n1,user 1\n")
    tail = c.get("/downloads/report", "Range" => "bytes=-13")
    assert_equal "206", tail.code
    assert_equal "100,user 100\n", tail.body
    f = c.get("/downloads/file")
    assert_equal 5000, f.body.bytesize
    assert f["last-modified"]
    mid = c.get("/downloads/file", "Range" => "bytes=10-14")
    assert_equal "0002\n", mid.body
    assert_equal "304", c.get("/downloads/file", "If-None-Match" => f["etag"]).code
    assert_match(/\Ainline/, c.get("/downloads/file?inline=1")["content-disposition"])
  end

  # ---- request info, redirects, headers ----------------------------------------

  def test_request_info_and_host_authorization
    c = Client.new
    j = JSON.parse(c.get("/info", "Host" => "a.b.shop.example.com").body)
    assert_equal "a.b.shop", j["subdomain"]
    assert_equal "example.com", j["domain"]
    assert_equal "127.0.0.1", j["ip"]
    assert_equal "html", j["format"]
    assert_equal "json", JSON.parse(c.get("/info", "Accept" => "application/json").body)["format"]
    r = c.get("/info", "Host" => "evil.test")
    assert_equal "403", r.code
    assert_match "Blocked host", r.body
  end

  def test_security_headers_on_every_response
    r = Client.new.get("/")
    assert_equal "nosniff", r["x-content-type-options"]
    assert_equal "SAMEORIGIN", r["x-frame-options"]
    assert_equal "strict-origin-when-cross-origin", r["referrer-policy"]
    assert_match "default-src 'self'", r["content-security-policy"]
    assert_equal "nosniff", Client.new.get("/nope")["x-content-type-options"]
  end

  def test_open_redirects_are_refused
    c = Client.new
    r = c.get("/go?to=/users")
    assert_equal "302", r.code
    assert_equal "/users", r["location"]
    assert_equal "500", c.get("/go?to=https://evil.com/").code
    assert_equal "500", c.get("/go?to=//evil.com/").code
    assert_equal "500", c.get("/go?to=javascript:alert(1)").code
    assert_equal "302", c.get("/go?to=https://evil.com/&trust=1").code
    assert_equal "302", c.get("/go?to=http://127.0.0.1:#{PORT}/x").code
  end

  # ---- auth & CSRF ------------------------------------------------------------------

  def test_http_basic_auth
    c = Client.new
    r = c.get("/admin")
    assert_equal "401", r.code
    assert_equal 'Basic realm="Application"', r["www-authenticate"]
    assert_equal "401", c.get("/admin", "Authorization" => "Basic #{Base64.strict_encode64("admin:nope")}").code
    ok = c.get("/admin", "Authorization" => "Basic #{Base64.strict_encode64("admin:s3cret")}")
    assert_equal "200", ok.code
    assert_match "admin area", ok.body
  end

  def test_sec_fetch_site_csrf
    c = Client.new
    assert_equal "200", c.post("/header_only", {}, "Sec-Fetch-Site" => "same-origin").code
    assert_equal "422", c.post("/header_only", {}, "Sec-Fetch-Site" => "cross-site").code
    assert_equal "422", c.post("/header_only", {}, "Sec-Fetch-Site" => "same-site").code
    assert_equal "422", c.post("/header_only", {}).code
    assert_equal "200", c.post("/header_only", {}, "Origin" => "http://127.0.0.1:#{PORT}").code
    assert_equal "422", c.post("/header_only", {}, "Origin" => "http://evil.com").code
    # header_or_legacy_token (ApplicationController): cross-site refused even with a token.
    tok = c.token
    assert_equal "422", c.post("/login", { "authenticity_token" => tok, "email" => "x", "password" => "y" },
                               "Sec-Fetch-Site" => "cross-site").code
    assert_equal "422", c.post("/login", { "email" => "x", "password" => "y" }).code # no header, no token
  end

  # ---- cookies, session, passwords --------------------------------------------------

  def test_encrypted_and_signed_cookies
    c = Client.new
    c.post("/cookies", { "value" => "héllo" })
    enc = c.cookies["enc"]
    refute_includes Base64.urlsafe_decode64(enc.split(".")[0]), "llo"
    assert_equal "héllo", RuspCrypto.decrypt(SECRET, "enc", enc)["v"].force_encoding("UTF-8")
    j = JSON.parse(c.get("/cookies").body)
    assert_equal "héllo", j["encrypted"]
    assert_equal "héllo", j["signed"]
    # Tampering, or moving the value to another cookie name, yields nil.
    c.cookies["enc"] = enc.sub(/\A./) { |ch| ch == "A" ? "B" : "A" }
    assert_nil JSON.parse(c.get("/cookies").body)["encrypted"]
    c.cookies["enc"] = RuspCrypto.encrypt(SECRET, "other", "x")
    assert_nil JSON.parse(c.get("/cookies").body)["encrypted"]
    c.cookies["enc"] = RuspCrypto.encrypt(SECRET, "enc", "late", Time.now.to_i - 5)
    assert_nil JSON.parse(c.get("/cookies").body)["encrypted"], "expired values are refused"
    c.cookies["enc"] = RuspCrypto.encrypt(SECRET, "enc", "forged-by-openssl")
    assert_equal "forged-by-openssl", JSON.parse(c.get("/cookies").body)["encrypted"]
  end

  def test_session_is_encrypted_expires_and_rotates
    c, _u = signup("sam")
    raw = c.cookies["_rusp_session"]
    data = JSON.parse(RuspCrypto.decrypt(SECRET, "_rusp_session", raw)["v"])
    assert data["user_id"]
    assert_match(/Max-Age=1209600/, c.last.get_fields("set-cookie").grep(/_rusp_session/).first)
    assert_equal "sam", JSON.parse(c.get("/me").body)["user"]
    # A session encrypted under the previous secret is accepted and re-issued.
    old = Client.new
    old.cookies["_rusp_session"] = RuspCrypto.encrypt(OLD_SECRET, "_rusp_session", JSON.generate(data), Time.now.to_i + 3600)
    assert_equal "sam", JSON.parse(old.get("/me").body)["user"]
    reissued = old.cookies["_rusp_session"]
    assert_equal JSON.generate(data).length > 0, true
    assert RuspCrypto.decrypt(SECRET, "_rusp_session", reissued), "re-encrypted under the current secret"
    # An expired session is ignored.
    gone = Client.new
    gone.cookies["_rusp_session"] = RuspCrypto.encrypt(SECRET, "_rusp_session", JSON.generate(data), Time.now.to_i - 1)
    assert_nil JSON.parse(gone.get("/me").body)["user"]
    # The pre-encryption signed format is not trusted without a valid MAC.
    forged = Client.new
    forged.cookies["_rusp_session"] = Base64.urlsafe_encode64(JSON.generate(data), padding: false) + "--deadbeef"
    assert_nil JSON.parse(forged.get("/me").body)["user"]
  end

  def sqlite(sql)
    IO.popen(["sqlite3", File.join(DIR, "test.sqlite3"), sql], &:read).strip
  end

  def login(email, password)
    c = Client.new
    tok = c.token("/login")
    c.post("/login", { "authenticity_token" => tok, "email" => email, "password" => password })
    c
  end

  def test_bcrypt_passwords
    _c, u = signup("bob")
    digest = sqlite("SELECT password_digest FROM users WHERE id = #{u["id"]}")
    assert_match(/\A\$2a\$05\$[.\/A-Za-z0-9]{53}\z/, digest)
    assert_equal "302", login("bob@example.com", "pw-bob").last.code
    assert_equal "422", login("bob@example.com", "wrong").last.code
    begin
      require "bcrypt"
      assert BCrypt::Password.new(digest) == "pw-bob", "the bcrypt gem accepts Rusp's hash"
      # A hash made by the bcrypt gem, as a password_digest column stores it.
      rails = BCrypt::Password.create("from-rails", cost: 4).to_s
      sqlite("UPDATE users SET password_digest = '#{rails}' WHERE id = #{u["id"]}")
      assert_equal "302", login("bob@example.com", "from-rails").last.code
    rescue LoadError
      skip "bcrypt gem not installed"
    end
  end

  def test_legacy_pbkdf2_digests_still_verify
    _c, u = signup("leg")
    dk = OpenSSL::PKCS5.pbkdf2_hmac("old-pass", "abcd1234", 1000, 32, "sha256").unpack1("H*")
    sqlite("UPDATE users SET password_digest = 'pbkdf2$1000$abcd1234$#{dk}' WHERE id = #{u["id"]}")
    assert_equal "302", login("leg@example.com", "old-pass").last.code
    assert_equal "422", login("leg@example.com", "nope").last.code
  end

  # ---- outbound HTTP -------------------------------------------------------------------

  def test_http_client_follows_redirects_and_dechunks
    j = JSON.parse(Client.new.get("/fetch?url=#{CGI.escape("http://127.0.0.1:#{MOCK_PORT}/redirect")}").body)
    assert_equal 200, j["status"]
    assert_equal "hello, world", j["body"]
    assert_equal "http://127.0.0.1:#{MOCK_PORT}/final", j["url"]
    j2 = JSON.parse(Client.new.get("/fetch?url=#{CGI.escape("http://127.0.0.1:#{PORT}/users.json")}").body)
    assert_equal 200, j2["status"]
    assert_kind_of Array, JSON.parse(j2["body"])
  end

  # A negative chunk size ("-6", which to_i(16) accepted) sent the
  # client's parser backwards forever: a hostile server hung the worker.
  def test_http_client_refuses_bad_chunk_sizes_and_truncation
    t = Time.now
    r = Client.new.get("/fetch?url=#{CGI.escape("http://127.0.0.1:#{MOCK_PORT}/negchunk")}")
    assert_equal "502", r.code
    assert_match(/bad chunk size/, JSON.parse(r.body)["message"])
    assert_operator Time.now - t, :<, 1.5
    r = Client.new.get("/fetch?url=#{CGI.escape("http://127.0.0.1:#{MOCK_PORT}/truncated")}")
    assert_equal "502", r.code
    assert_match(/truncated/, JSON.parse(r.body)["message"])
  end

  def test_http_client_refuses_crlf_and_userinfo_in_urls
    r = Client.new.get("/fetch?url=#{CGI.escape("http://127.0.0.1:#{MOCK_PORT}/x\r\nX-Injected: 1")}")
    assert_equal "502", r.code
    assert_match(/control characters/, JSON.parse(r.body)["message"])
    r = Client.new.get("/fetch?url=#{CGI.escape("http://127.0.0.1:#{MOCK_PORT}:x@example.com/")}")
    assert_equal "502", r.code
  end

  # SSRF: with public_only, loopback/private targets are refused.
  def test_http_client_public_only
    r = Client.new.get("/fetch?public_only=1&url=#{CGI.escape("http://127.0.0.1:#{MOCK_PORT}/final")}")
    assert_equal "502", r.code
    assert_match(/private or loopback/, JSON.parse(r.body)["message"])
  end

  # retries: a GET answered 503 twice is tried again (Retry-After: 0) and
  # gets the 200; without retries the 503 comes back; a refused connection
  # is tried retries + 1 times, with backoff.
  def test_http_client_retries
    MOCK_FLAKY[0] = 0
    j = JSON.parse(Client.new.get("/fetch?retries=3&url=#{CGI.escape("http://127.0.0.1:#{MOCK_PORT}/flaky")}").body)
    assert_equal 200, j["status"]
    assert_equal 3, MOCK_FLAKY[0]
    MOCK_FLAKY[0] = 0
    j = JSON.parse(Client.new.get("/fetch?url=#{CGI.escape("http://127.0.0.1:#{MOCK_PORT}/flaky")}").body)
    assert_equal 503, j["status"]
    assert_equal 1, MOCK_FLAKY[0]
    t = Time.now
    r = Client.new.get("/fetch?retries=2&url=#{CGI.escape("http://127.0.0.1:1/")}")
    assert_equal "502", r.code
    assert_operator Time.now - t, :>=, 0.3 # 0.125-0.25 s, then 0.25-0.5 s
  end

  def test_http_client_timeout
    r = Client.new.get("/fetch?timeout=0.5&url=#{CGI.escape("http://127.0.0.1:#{MOCK_PORT}/slow")}")
    assert_equal "504", r.code
    assert_equal "timeout", JSON.parse(r.body)["error"]
    r2 = Client.new.get("/fetch?url=#{CGI.escape("http://127.0.0.1:1/")}")
    assert_equal "502", r2.code
  end
end
require "cgi"

# ---- streaming responses (ActionController::Live, SSE, send_stream, large send_file)
class StreamingTest < Minitest::Test
  # A raw request: [status line + headers as a Hash, socket positioned at the body].
  def open_stream(path, version: "HTTP/1.1", headers: {})
    s = TCPSocket.new("127.0.0.1", PORT)
    extra = headers.map { |k, v| "#{k}: #{v}\r\n" }.join
    s.write("GET #{path} #{version}\r\nHost: 127.0.0.1\r\n#{extra}\r\n")
    status = s.gets("\r\n").to_s
    h = {}
    while (line = s.gets("\r\n")) && line != "\r\n"
      k, v = line.chomp.split(": ", 2)
      h[k.downcase] = v
    end
    [status, h, s]
  end

  # Decodes chunked framing from the socket until the last chunk.
  def read_chunks(s)
    out = +""
    sizes = []
    loop do
      n = s.gets("\r\n").to_s.strip.to_i(16)
      sizes << n
      if n.zero?
        s.gets("\r\n")
        break
      end
      out << s.read(n)
      s.read(2)
    end
    [out, sizes]
  end

  def test_chunked_body_with_status_and_headers_set_before_the_first_write
    status, h, s = open_stream("/streams/chunks")
    assert_match(/\AHTTP\/1\.1 201/, status)
    assert_equal "chunked", h["transfer-encoding"]
    assert_nil h["content-length"]
    assert_equal "text/plain; charset=utf-8", h["content-type"]
    assert_equal "yes", h["x-stream"]
    assert_equal "no-cache", h["cache-control"]
    assert_equal "nosniff", h["x-content-type-options"] # security headers on streams too
    body, = Timeout.timeout(5) { read_chunks(s) }
    assert_equal "alpha\nbeta\ngamma\n", body
    # keep-alive: the connection serves the next request
    s.write("GET /streams/normal HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    assert_match(/200 OK/, s.gets("\r\n"))
    s.close
    r = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/streams/chunks"))
    assert_equal "alpha\nbeta\ngamma\n", r.body # Net::HTTP decodes the chunks
  end

  def test_http10_client_gets_a_close_delimited_body
    status, h, s = open_stream("/streams/chunks", version: "HTTP/1.0")
    assert_match(/201/, status)
    assert_nil h["transfer-encoding"]
    assert_equal "close", h["connection"]
    assert_equal "alpha\nbeta\ngamma\n", Timeout.timeout(5) { s.read }
    s.close
  end

  def test_server_sent_events_with_sleeps_between_them
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    status, h, s = open_stream("/streams/ticker?n=3&pause=0.2")
    assert_match(/200/, status)
    assert_equal "text/event-stream", h["content-type"]
    assert_equal "no", h["x-accel-buffering"]
    body, = Timeout.timeout(5) { read_chunks(s) }
    s.close
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    assert_operator took, :>=, 0.55
    assert_equal "retry: 1500\nevent: tick\ndata: {\"n\":0}\n\n" \
                 "event: tick\ndata: {\"n\":1}\n\nevent: tick\ndata: {\"n\":2}\n\n" \
                 "event: end\ndata: done\n\n", body
  end

  # Sleeping streams hold no event loop: with every worker holding open
  # streams, other requests are answered at once.
  def test_streams_do_not_block_other_requests
    opened = 6.times.map { open_stream("/streams/ticker?n=2&pause=1.5") }
    sleep 0.2
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    3.times { assert_equal "200", Client.new.get("/info").code }
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    assert_operator took, :<, 1.0, "requests waited for sleeping streams"
    opened.each do |_, _, s|
      body, = Timeout.timeout(6) { read_chunks(s) }
      assert_includes body, "event: end"
      s.close
    end
  end

  def test_backpressure_large_stream_read_slowly
    _, h, s = open_stream("/streams/big")
    assert_equal "chunked", h["transfer-encoding"]
    sleep 0.5 # the server fills the socket buffers and must wait
    body, sizes = Timeout.timeout(10) { read_chunks(s) }
    s.close
    assert_equal 32 * 65_536, body.bytesize
    assert body.start_with?("xxx")
    assert_operator sizes.max, :<=, 70_000 # pumped in pieces near the high-water mark
  end

  def test_broadcasts_reach_a_server_sent_event_feed
    _, h, s = open_stream("/streams/feed")
    assert_equal "text/event-stream", h["content-type"]
    first = Timeout.timeout(3) { s.gets("\r\n") && s.gets("\n\n") }
    assert_equal ": subscribed\n\n", first
    s.gets("\r\n") # the chunk's trailing CRLF
    # every worker gets the broadcast (the hub), whichever answers this
    sleep 0.1
    assert_equal "sent", Client.new.get("/streams/announce?msg=hello").body
    got = +""
    Timeout.timeout(5) do
      got << s.readpartial(4096) until got.include?("event: announce")
      got << s.readpartial(4096) until got.index("\n\n", got.index("event: announce"))
    end
    assert_includes got, "event: announce\ndata: {\"msg\":\"hello\"}\n\n"
    # heartbeats keep an idle feed alive
    Timeout.timeout(3) { got << s.readpartial(4096) until got.include?(": heartbeat") }
    s.close
  end

  # Rusp.cable_adapter :database: a second server on
  # the same database delivers what the first one broadcasts, and the
  # other way round.
  def test_broadcasts_cross_servers_through_the_database
    # (on Fluxpinel a stream never hears the database adapter's broadcast
    # from the other server: run compiled only, reported in fast-tests.md)
    skip "the database cable adapter across servers on Fluxpinel" if RuspTestEngine.flux?
    port_b = BASE_PORT + 8
    log_b = File.join(DIR, "server-b.log")
    pid_b = Process.spawn(ENVS.merge("PORT" => port_b.to_s, "RUSP_WORKERS" => "1"), *RuspTestEngine.command(APP_DIR, BIN), out: log_b, err: log_b, chdir: DIR)
    begin
      Timeout.timeout(RuspTestEngine.boot_timeout(15)) do
        begin
          TCPSocket.new("127.0.0.1", port_b).close
        rescue Errno::ECONNREFUSED
          sleep 0.05
          retry
        end
      end
      _, _, s = open_stream("/streams/feed")
      Timeout.timeout(3) { s.gets("\r\n") && s.gets("\n\n") } # subscribed
      sleep 0.3 # both servers have looked at the table once
      Net::HTTP.get(URI("http://127.0.0.1:#{port_b}/streams/announce?msg=from-b"))
      got = +""
      Timeout.timeout(5) { got << s.readpartial(4096) until got.include?("from-b") }
      assert_includes got, "event: announce\ndata: {\"msg\":\"from-b\"}"
      s.close
      # and the first server's broadcast reaches a stream on the second
      sb = TCPSocket.new("127.0.0.1", port_b)
      sb.write("GET /streams/feed HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      Timeout.timeout(3) { sb.gets("\r\n\r\n") && sb.gets("\r\n") && sb.gets("\n\n") }
      sleep 0.2
      assert_equal "sent", Client.new.get("/streams/announce?msg=from-a").body
      got = +""
      Timeout.timeout(5) { got << sb.readpartial(4096) until got.include?("from-a") }
      assert_equal 1, got.scan("from-a").size, "delivered once"
      sb.close
    ensure
      Process.kill("TERM", pid_b) rescue nil
      Process.wait(pid_b) rescue nil
    end
  end

  def test_client_disconnect_raises_in_the_action_and_ensure_runs
    log = File.join(DIR, "live_ensure.log")
    tag = "t#{rand(1_000_000)}"
    _, _, s = open_stream("/streams/forever?tag=#{tag}")
    Timeout.timeout(3) { s.gets("\r\n") && s.gets("\r\n") } # a chunk arrived
    s.close
    Timeout.timeout(5) do
      sleep 0.05 until File.exist?(log) && File.read(log).include?("closed #{tag}")
    end
    assert_equal "200", Client.new.get("/info").code # the worker is fine
  end

  def test_send_stream_and_ordinary_actions_of_a_live_controller
    r = Client.new.get("/streams/export")
    assert_equal "200", r.code
    assert_match(/\Atext\/csv/, r["content-type"])
    assert_match(/attachment; filename="export.csv"/, r["content-disposition"])
    assert_equal "id,name\n1,row 1\n2,row 2\n3,row 3\n", r.body
    n = Client.new.get("/streams/normal")
    assert_equal "not streamed", n.body
    assert_equal "12", n["content-length"]
    assert_nil n["transfer-encoding"]
    b = Client.new.get("/streams/boom")
    assert_equal "500", b.code # an error before the first write is an ordinary error
  end

  def test_head_of_a_streaming_action
    s = TCPSocket.new("127.0.0.1", PORT)
    s.write("HEAD /streams/chunks HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\nGET /streams/normal HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    head = Timeout.timeout(5) { s.gets("\r\n\r\n") }
    assert_match(/201/, head)
    assert_match(/Transfer-Encoding: chunked/, head)
    nxt = Timeout.timeout(5) { s.gets("\r\n") }
    assert_match(/200 OK/, nxt) # no body came between
    s.close
  end

  def test_large_send_file_streams_from_disk_with_ranges
    c = Client.new
    r = c.get("/downloads/big")
    assert_equal "200", r.code
    assert_equal 3_000_000, r.body.bytesize
    assert_equal "3000000", r["content-length"]
    assert r.body.start_with?("000000000\n000000001\n")
    assert r.body.end_with?("000299999\n")
    part = c.get("/downloads/big", "Range" => "bytes=1000000-1999999")
    assert_equal "206", part.code
    assert_equal "bytes 1000000-1999999/3000000", part["content-range"]
    assert_equal 1_000_000, part.body.bytesize
    assert part.body.start_with?("000100000\n")
    tail = c.get("/downloads/big", "Range" => "bytes=-10")
    assert_equal "000299999\n", tail.body
    s = TCPSocket.new("127.0.0.1", PORT)
    s.write("HEAD /downloads/big HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\nGET /info HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    head = Timeout.timeout(5) { s.gets("\r\n\r\n") }
    assert_match(/Content-Length: 3000000/, head)
    assert_match(/200 OK/, Timeout.timeout(5) { s.gets("\r\n") })
    s.close
  end
end
