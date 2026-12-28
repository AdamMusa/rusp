# In-process fuzzers for Rusp's parsers, compiled by Spinel (fast: no
# sockets, millions of inputs): the HTTP/1.1 request parser (with the C
# head scanners and Rusp::HttpGuard), JSON (parse, parse_untrusted,
# generate), multipart bodies, query strings and percent-decoding, the C
# request-parameter decoder against the Ruby one (params-json,
# params-form: Rusp::ParamsNative must give every value Params.flatten_json
# and Params.parse_query give, or decline), the C route matcher against
# Router#walk on mutated paths (route), cookie
# jars and the signed/encrypted cookie readers, the cable message
# scanner and WebSocket unmasking, the Redis (RESP2/RESP3)
# reply parser, the TLS client's handshake message
# parsers (ServerHello / HelloRetryRequest, TLS 1.2 ServerKeyExchange,
# Certificate lists and the X.509 parser under them) and P-256 point
# decoding and ECDH (C), incoming webhook signature headers and DER
# ECDSA signatures and keys (the SendGrid ingress) -- plus the PostgreSQL and MySQL client
# protocol readers, driven by fake servers (CRuby, below) that answer with
# mutated protocol transcripts.
#
# A target must never crash or hang, and may only raise the errors its
# callers handle (e.g. JSON::ParserError, Rusp::BadRequest); any other
# exception is reported with the input that caused it.
#
#   ruby test/fuzz/parsers.rb              # every target
#   ruby test/fuzz/parsers.rb --asan       # compiled with -fsanitize=address,undefined
#   FUZZ_SEED=1 FUZZ_ITERS=200000 FUZZ_DB_ITERS=3000 ruby test/fuzz/parsers.rb http json
#
# A failing input is written to tmp/fuzz/<target>-<n>.bin.
require "socket"
require "fileutils"
require "openssl"
require "json"
require "timeout"

ROOT = File.expand_path("../..", __dir__)
SPINEL = ENV["SPINEL"] || File.join(Dir.home, "spinel-src-dl/spinel/spinel")
ASAN = ARGV.delete("--asan")
SEED = (ENV["FUZZ_SEED"] || rand(1 << 30)).to_i
ITERS = (ENV["FUZZ_ITERS"] || 100_000).to_i
DB_ITERS = (ENV["FUZZ_DB_ITERS"] || 300).to_i
TARGETS = ARGV.empty? ? %w[http json multipart query params-json params-form route cookies cable tls p256 resp webhook gcp_key pg mysql] : ARGV.dup
BUILD = File.join(ROOT, "build/fuzz")
OUT = File.join(ROOT, "tmp/fuzz")
FileUtils.mkdir_p(BUILD)
$stdout.sync = true
puts "parser fuzz: seed #{SEED}, #{ITERS} inputs per target, #{DB_ITERS} per database protocol#{ASAN ? ", ASan+UBSan" : ""}"

# ---- corpus -----------------------------------------------------------------------

CORPUS = {
  "http" => [
    "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
    "GET /posts?a=1&b=%20&c[]=2 HTTP/1.1\r\nHost: example.com:8080\r\nAccept: text/html;q=0.9, application/json\r\nCookie: a=1; b=2\r\n\r\n",
    "POST /p HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 7\r\n\r\na=1&b=2",
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=1\r\nhello\r\n0\r\nTrailer: x\r\n\r\n",
    "GET /a HTTP/1.0\r\n\r\nGET /b HTTP/1.1\r\nConnection: close\r\n\r\n",
    "PUT /u HTTP/1.1\r\nContent-Length: 3\r\nContent-Type: multipart/form-data; boundary=XB\r\n\r\nabc",
    "OPTIONS * HTTP/1.1\r\nHost: x\r\nOrigin: http://o\r\nAccess-Control-Request-Method: POST\r\n\r\n",
    "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
  ],
  "json" => [
    "{\"a\":1,\"b\":[true,false,null],\"c\":{\"d\":\"e\\u00e9\\n\"},\"f\":-1.5e10}",
    "[1,2,3,{\"x\":\"\\ud83d\\ude00\"},\"<script>\"]",
    "{\"user\":{\"name\":\"a\",\"tags\":[\"x\",\"y\"],\"age\":12345678901234567890}}",
    "\"just a string\"", "123", "[[[[[[[]]]]]]]", "{\"a\":{\"b\":{\"c\":{}}}} ", "/* c */ [1] // x"
  ],
  "multipart" => [
    "--XB\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--XB\r\nContent-Disposition: form-data; name=\"f\"; filename=\"x.png\"\r\nContent-Type: image/png\r\n\r\nPNGDATA\r\n--XB--\r\n",
    "preamble\r\n--XB\r\nContent-Disposition: form-data; name=\"u[name]\"; filename*=UTF-8''%E2%9C%93.txt\r\n\r\nv\r\n--XB--",
    "--XB\r\n\r\nnoheaders\r\n--XB--\r\n"
  ],
  "query" => [
    "a=1&b=2&c=%20%2F%zz&d&&e=+x+", "post[title]=x&post[tags][]=1&post[tags][]=2", "%00null=%00null&x=%E2%9C%93", "=&==&a=%"
  ],
  "params-json" => [
    "{\"article\":{\"title\":\"Hi \\u00e9\\n\",\"body\":\"x\",\"author_id\":1,\"published\":true}}",
    "{\"a\":{\"b\":{\"c\":[1, 2.50, {\"d\":null, \"d\":[]}]},\"e\":-0,\"f\":1.5e10,\"g\":\"\\ud83d\\ude00\",\"h\":-0.0},\"a[b]\":2} /* c */",
    "{\"p\":{\"t\":1,\"x]\":2,\"]\":3,\"y][\":4},\"p[t]\":3,\"\":{\"k\":\"v\",\"\":{\"z\":1}},\"d\":1,\"d\":2,\"p[]\":5}",
    "{\"a\":1,\"a\":{\"b\":1},\"n\":12345678901234567890123,\"m\":-9223372036854775808,\"s\":\"\\u0000null\",\"u\":\"\\udc00\\u0041\\/\"} // x",
    "{\"user\":{\"tags\":[\"x\",\"y\"],\"age\":1e2,\"w\":0.0001,\"v\":1E-5,\"q\":123.456e-7,\"raw\":\"\xff\xfe\"}}",
    "  {}  ", "[1]", "{\"a\":{\"b\":{}}}"
  ],
  "params-form" => [
    "post%5Btitle%5D=Hi&post%5Btags%5D%5B%5D=1&post%5Btags%5D%5B%5D=2&x=%00null&&=&y=%E2%9C%93",
    "a=%ff&b=%C0%80&c=%ED%A0%80&d=%F4%90%80%80&e=+%2B+&f=%F0%9F%98%80&g=%e2%82",
    "page=3&per=20&sort[by]=name&sort[dir]=asc&sort[by]=id&%00null&k=%", "a[b]=1&a=2&a[b]]=3&a[]=4&a[c]d]=5"
  ],
  "route" => [
    "/posts/42", "/posts/42/comments/7", "/posts/new", "/posts/1/edit", "/files/a/b%20c/d.txt", "/n/123", "/n/abc",
    "/a/1/b/2/c/3", "/admin/users/9", "/u/caf%C3%A9+x", "/posts//comments", "/posts/42/", "/posts/42/comments/", "/x%2Fy"
  ],
  "cookies" => [
    "a=1; b=2; _rusp_session=abc.def.ghi", "x=%20y; theme=dark--0123abcd; =; ;;", "_rusp_session=AAAA.AAAAAAAAAAAAAAAA.AAAAAAAAAAAAAAAAAAAAAA"
  ],
  "webhook" => [
    "t=1700000000,v1=0c8670ed117751cc551a20e35839447075c42800ea3cf3e8a2fbda99cd1e6edd,v1=00,v0=ab",
    "sha256=757107ea0eb2509fc211221cce984b8a37570b6d7586c22c46f4379c8b043e17",
    "izHHT/+BTdk+hYqCeTleJqTG0no7sCTO4rIZEi9fnxs=",
    ["3044022019a2cf20f40990f7affe4a2763627e42e97beac453b8551d4d183bed1f3d86e702206f64a2a3c6472f5700a21fa41b6cb7ce9470573d5729906f6457bece18250f97"].pack("H*"),
    ["3059301306072a8648ce3d020106082a8648ce3d03010703420004962f09a11d6e07a3ebf7247375d24113ca6bf653340284d614385bae3c130ab3d198fb6164860c1b5e600e54c6bb5f17f2ac56a2099f8e1be50b35c34281efc2"].pack("H*")
  ],
  "cable" => [
    "{\"command\":\"message\",\"identifier\":\"{\\\"channel\\\":\\\"ChatChannel\\\",\\\"room\\\":\\\"a\\\"}\",\"data\":\"{\\\"action\\\":\\\"speak\\\",\\\"body\\\":\\\"hi\\\",\\\"n\\\":5,\\\"t\\\":true,\\\"z\\\":null}\"}",
    "{\"identifier\":\"{\\\"channel\\\":\\\"X\\\"}\",\"command\":\"subscribe\"}",
    "{\"command\":\"message\",\"data\":\"{\\\"action\\\":\\\"a\\\",\\\"x\\\":-12}\",\"identifier\":\"i\"}"
  ],
  "resp" => [
    "+OK\r\n", "-ERR unknown command\r\n", ":12345\r\n", "$5\r\nhello\r\n", "$-1\r\n", "*-1\r\n",
    "*3\r\n$7\r\nmessage\r\n$11\r\nrusp:cable\r\n$12\r\n[\"a\",\"b\",1]\r\n",
    "*2\r\n*2\r\n:1\r\n+two\r\n%2\r\n+k\r\n,1.5e3\r\n$1\r\nx\r\n#t\r\n",
    "%2\r\n+server\r\n+redis\r\n+proto\r\n:3\r\n", "~2\r\n_\r\n(12345678901234567890123\r\n",
    ">3\r\n+message\r\n+ch\r\n=8\r\ntxt:body\r\n", "|1\r\n+ttl\r\n:3600\r\n+value\r\n", "!21\r\nSYNTAX invalid syntax\r\n",
    ",inf\r\n,-nan\r\n#f\r\n", "*2\r\n$3\r\nfoo\r\n$3\r\nbar\r\n:1\r\n:2\r\n"
  ]
}

# TLS handshake messages as servers send them (header included).
module TLSCorpus
  def self.msg(type, body) = [type].pack("C") + [body.bytesize].pack("N").byteslice(1, 3) + body
  def self.ext(t, d) = [t, d.bytesize].pack("nn") + d

  def self.hello(random, sid, suite, exts)
    e = exts.join
    msg(2, "\x03\x03".b + random + [sid.bytesize].pack("C") + sid + [suite].pack("n") + "\x00".b + [e.bytesize].pack("n") + e)
  end

  def self.build
    key = OpenSSL::PKey::EC.generate("prime256v1")
    c = OpenSSL::X509::Certificate.new
    c.version = 2
    c.serial = 1
    c.subject = c.issuer = OpenSSL::X509::Name.parse("/CN=localhost")
    c.public_key = key
    c.not_before = Time.now - 60
    c.not_after = Time.now + 3600
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = ef.issuer_certificate = c
    c.add_extension(ef.create_extension("subjectAltName", "DNS:localhost", false))
    c.sign(key, OpenSSL::Digest.new("SHA256"))
    der = c.to_der.b
    u24 = ->(n) { [n].pack("N").byteslice(1, 3) }
    pt = key.public_key.to_bn.to_s(2).b
    params = "\x03\x00\x17".b + [pt.bytesize].pack("C") + pt
    sig = key.sign("SHA256", "x")
    rnd = "\x11".b * 32
    sid = "\x22".b * 32
    hrr = ["cf21ad74e59a6111be1d8c021e65b891c2a211167abb8c5e079e09e2c8a8339c"].pack("H*").b
    [
      hello(rnd, "".b, 0xc02f, [ext(0xff01, "\x00".b), ext(23, "".b), ext(11, "\x01\x00".b)]),
      hello(rnd, sid, 0x1301, [ext(43, "\x03\x04".b), ext(51, "\x00\x1d\x00\x20".b + "\x09".b * 32)]),
      hello(hrr, sid, 0x1302, [ext(43, "\x03\x04".b), ext(51, "\x00\x17".b), ext(44, "\x00\x04abcd".b)]),
      hello(rnd.byteslice(0, 24) + "DOWNGRD\x01".b, sid, 0xc02b, []),
      msg(12, params + "\x04\x03".b + [sig.bytesize].pack("n") + sig),
      msg(12, "\x03\x00\x1d\x20".b + "\x05".b * 32 + "\x08\x04\x01\x00".b + "\x01".b * 256),
      msg(11, u24.(der.bytesize + 3) + u24.(der.bytesize) + der),
      msg(11, u24.(2 * der.bytesize + 6) + u24.(der.bytesize) + der + u24.(der.bytesize) + der)
    ]
  end
end
CORPUS["tls"] = TLSCorpus.build
P256_POINTS = Array.new(3) { OpenSSL::PKey::EC.generate("prime256v1") }
# Google service-account key files and the RSA keys in them (the gcs integration).
FZ_RSA = OpenSSL::PKey::RSA.new(1024)
CORPUS["gcp_key"] = [
  JSON.generate("type" => "service_account", "client_email" => "a@b.iam.gserviceaccount.com", "private_key_id" => "k",
                "private_key" => FZ_RSA.private_to_pem, "token_uri" => "https://oauth2.googleapis.com/token"),
  FZ_RSA.private_to_pem, FZ_RSA.to_pem, FZ_RSA.private_to_der.b, FZ_RSA.to_der.b,
  "{\"type\":\"service_account\",\"client_email\":\"x@y\",\"private_key\":\"-----BEGIN PRIVATE KEY-----\\nMIIB\\n-----END PRIVATE KEY-----\\n\"}"
]
CORPUS["p256"] = P256_POINTS.map { |k| ("\x42".b * 31 + "\x07".b) + k.public_key.to_bn.to_s(2).b } +
                 [("\xff".b * 32) + "\x04".b + "\x00".b * 64, ("\x00".b * 32) + "\x04".b]
CORPUS.freeze

# ---- the Spinel driver --------------------------------------------------------------

def lit(list)
  "[" + list.map { |s| s.b.dump }.join(", ") + "].map { |s| s.b }"
end

driver = <<~RUBY
  require_relative #{File.join(ROOT, "lib/rusp").dump}
  require_relative #{File.join(ROOT, "lib/rusp/record/base").dump}
  require_relative #{File.join(ROOT, "lib/rusp/crypto/base64").dump}
  require_relative #{File.join(ROOT, "lib/rusp/crypto/digest").dump}
  require_relative #{File.join(ROOT, "lib/rusp/record/adapters/remote").dump}
  require_relative #{File.join(ROOT, "lib/rusp/crypto/secure_random").dump}
  require_relative #{File.join(ROOT, "gems/rusp_pg/postgresql").dump}
  require_relative #{File.join(ROOT, "gems/rusp_mysql/mysql").dump}
  require_relative #{File.join(ROOT, "gems/rusp_mysql/mysql_rsa").dump}
  require_relative #{File.join(ROOT, "lib/rusp/net/tls").dump}
  require_relative #{File.join(ROOT, "lib/rusp/integrations/redis/redis").dump}
  require_relative #{File.join(ROOT, "lib/rusp/integrations/webhooks/webhook_verify").dump}
  require_relative #{File.join(ROOT, "lib/rusp/net/x509").dump}
  require_relative #{File.join(ROOT, "lib/rusp/net/http_client").dump}
  require_relative #{File.join(ROOT, "lib/rusp/crypto/rsa").dump}
  require_relative #{File.join(ROOT, "lib/rusp/integrations/gcs/google_auth").dump}

  # A 31-bit LCG: no 64-bit overflow (Spinel raises on Integer overflow).
  $fz = 1
  def fz_seed(s)
    $fz = (s & 0x7fffffff) | 1
  end

  def fz_rand(n)
    $fz = ($fz * 1103515245 + 12345) & 0x7fffffff
    n <= 1 ? 0 : ($fz >> 4) % n
  end

  FZ_BYTES = "\\r\\n\\0:;=&%\\"{}[],\\\\/ \\t-+.0123456789abcxyz\\xff\\xc3\\xa9\\xe2\\x80\\xa8".b
  FZ_TOKENS = ["\\r\\n", "\\r\\n\\r\\n", "Content-Length: ", "Transfer-Encoding: chunked\\r\\n", "%00", "%0d%0a", "\\\\u0000",
               "\\\\ud800", "99999999999999999999", "-1", "1e999", "--XB\\r\\n", "--XB--", "\\n", "\\r", " ", "\\x00", "\\xff\\xfe",
               "{\\"a\\":", "[", "]]]]", "\\"", "\\\\\\"", "filename=\\"../../etc/passwd\\"", "name=\\"a[b][c]\\"", "0\\r\\n\\r\\n",
               "fffffffffffffffff\\r\\n", "Host: \\r\\n", " Transfer-Encoding: chunked\\r\\n"].map { |s| s.b }

  def fz_mutate(s, corpus)
    out = s.b
    k = 1 + fz_rand(4)
    while k > 0
      k -= 1
      n = out.bytesize
      case fz_rand(9)
      when 0 # flip a byte
        if n > 0
          i = fz_rand(n)
          out = out.byteslice(0, i).to_s + (fz_rand(256)).chr.b + out.byteslice(i + 1, n - i - 1).to_s
        end
      when 1 # insert an interesting byte
        i = fz_rand(n + 1)
        out = out.byteslice(0, i).to_s + FZ_BYTES.byteslice(fz_rand(FZ_BYTES.bytesize), 1).to_s + out.byteslice(i, n - i).to_s
      when 2 # insert a token
        i = fz_rand(n + 1)
        out = out.byteslice(0, i).to_s + FZ_TOKENS[fz_rand(FZ_TOKENS.size)] + out.byteslice(i, n - i).to_s
      when 3 # delete a range
        if n > 0
          i = fz_rand(n)
          l = 1 + fz_rand(16)
          l = n - i if i + l > n
          out = out.byteslice(0, i).to_s + out.byteslice(i + l, n - i - l).to_s
        end
      when 4 # duplicate a range
        if n > 0
          i = fz_rand(n)
          l = 1 + fz_rand(64)
          l = n - i if i + l > n
          piece = out.byteslice(i, l).to_s
          r = 1 + fz_rand(8)
          out = out.byteslice(0, i).to_s + (piece * r) + out.byteslice(i, n - i).to_s
        end
      when 5 # splice another input
        o = corpus[fz_rand(corpus.size)]
        i = fz_rand(n + 1)
        j = fz_rand(o.bytesize + 1)
        out = out.byteslice(0, i).to_s + o.byteslice(j, o.bytesize - j).to_s
      when 6 # truncate
        out = out.byteslice(0, fz_rand(n + 1)).to_s
      when 7 # a run of one byte
        i = fz_rand(n + 1)
        out = out.byteslice(0, i).to_s + (FZ_BYTES.byteslice(fz_rand(FZ_BYTES.bytesize), 1).to_s * (1 + fz_rand(300))) + out.byteslice(i, n - i).to_s
      else # swap two bytes
        if n > 1
          i = fz_rand(n)
          j = fz_rand(n)
          a = out.getbyte(i).to_i
          b = out.getbyte(j).to_i
          out.setbyte(i, b)
          out.setbyte(j, a)
        end
      end
    end
    out.bytesize > 70_000 ? out.byteslice(0, 70_000).to_s : out
  end

  $fz_bad = 0
  def fz_fail(target, data, e)
    $fz_bad += 1
    path = #{OUT.dump} + "/" + target + "-" + $fz_bad.to_s + ".bin"
    Dir.mkdir(#{File.dirname(OUT).dump}) unless Dir.exist?(#{File.dirname(OUT).dump})
    Dir.mkdir(#{OUT.dump}) unless Dir.exist?(#{OUT.dump})
    File.binwrite(path, data)
    puts "UNEXPECTED " + target + ": " + e.class.name.to_s + ": " + e.message.to_s[0, 200] + " -> " + path
  end

  def fz_http(data)
    $rusp_require_host = false # (inputs without a Host field still reach the deeper paths)
    pr = Rusp::Parser.new(8192, 65_536)
    off = 0
    n = 0
    while n < 64
      n += 1
      r = pr.parse(data, off)
      if r.nil?
        st = pr.status
        raise "bad status " + st.to_s unless [1, 400, 413, 431, 501, 505].include?(st)
        break
      end
      no = pr.next_off
      raise "next_off went backwards" if no <= off
      raise "next_off past the data" if no > data.bytesize
      off = no
      r.headers.each { |k, v| k.bytesize + v.bytesize }
      r.host_name
      r.format
      r.content_type_param("boundary")
      r.accept_formats_safe if false
      begin
        r.query_params
      rescue Rusp::BadRequest
        nil
      end
      break if off >= data.bytesize
    end
  end

  def fz_json(data)
    v = nil
    begin
      v = JSON.parse(data)
    rescue JSON::ParserError
      return
    end
    begin
      JSON.parse(JSON.generate(v))
    rescue JSON::GeneratorError
      nil
    end
    begin
      JSON.parse_untrusted(data)
    rescue JSON::ParserError
      nil
    end
  end

  def fz_multipart(data)
    m = nil
    begin
      m = Rusp::Multipart.parse(data, "XB")
    rescue Rusp::BadRequest, Rusp::PayloadTooLarge
      return
    end
    m.fields.each { |k, v| k.bytesize + v.bytesize }
    m.files.each { |f| f.original_filename.bytesize + f.size }
    m.cleanup
  end

  def fz_query(data)
    t = Rusp::Params.table
    begin
      Rusp::Params.parse_query(data.dup.force_encoding(Encoding::UTF_8), t)
    rescue Rusp::BadRequest
      nil
    end
    Rusp::Params.unescape(data.dup.force_encoding(Encoding::UTF_8))
  end

  # The arena's entries (key, raw type) in order, read the way the C
  # readers read them.
  def fz_arena_keys(a)
    keys = [""]
    keys.pop
    off = 0
    n = a.bytesize
    while off + 9 <= n
      kl = a.getbyte(off).to_i | (a.getbyte(off + 1).to_i << 8) | (a.getbyte(off + 2).to_i << 16) | (a.getbyte(off + 3).to_i << 24)
      vl = a.getbyte(off + 4).to_i | (a.getbyte(off + 5).to_i << 8) | (a.getbyte(off + 6).to_i << 16) | (a.getbyte(off + 7).to_i << 24)
      raise "arena entry past its end" if off + 9 + kl + vl > n
      keys << a.byteslice(off + 9, kl).to_s.force_encoding(Encoding::UTF_8)
      off += 9 + kl + vl
    end
    raise "arena ends inside an entry" if off != n
    keys
  end

  # Rusp::ParamsNative against Params.flatten_json / Params.parse_query on
  # the same bytes (a body, then a query string, as Params#table merges
  # them): when C gives an arena, every key of the Ruby table must be in it
  # with the same value, nothing else, and every params.require(prefix)
  # table must read the same through rusp_pa_sub_find.
  def fz_params(data, kind)
    cut = fz_rand(4) == 0 ? fz_rand(data.bytesize + 1) : data.bytesize
    body = data.byteslice(0, cut).to_s
    qs = data.byteslice(cut, data.bytesize - cut).to_s
    rt = Rusp::Params.table
    refused = false
    begin
      if kind == 2
        Rusp::Params.merge_json(body, rt) unless body.empty?
      else
        Rusp::Params.parse_query(body, rt)
      end
      Rusp::Params.parse_query(qs, rt)
    rescue Rusp::BadRequest, JSON::GeneratorError # (an array holding a string that is not UTF-8)
      refused = true
    end
    bl = body.bytesize
    ql = qs.bytesize
    mo = JSON::UNTRUSTED_MAX_OBJECT_KEYS
    mk = JSON::UNTRUSTED_MAX_KEYS
    me = Rusp::Params::MAX_PARAMS - 1
    a = Rusp::ParamsNative.rusp_pa_build(body, bl, kind, qs, ql, mo, mk, me)
    return if Rusp::ParamsNative.rusp_pa_res != 0 # declined: the Ruby decoder answers
    raise "C decoded what the Ruby decoder refuses" if refused
    al = a.bytesize
    rt.each do |k, v|
      kl = k.bytesize
      pk = Rusp::ParamsNative.rusp_pa_find(a, al, k, kl)
      raise "key missing from the arena: " + k.inspect if pk < 0
      got = Rusp::Params.arena_value(a, pk)
      raise "value of " + k.inspect + ": C " + got.inspect + ", Ruby " + v.inspect unless got == v
      br = k.index("[")
      next if br.nil? || br == 0
      pre = k[0, br].to_s
      pl = pre.bytesize
      sub = Rusp::Params.sub_table(rt, pre + "[")
      any = Rusp::ParamsNative.rusp_pa_sub_any(a, al, pre, pl) == 1
      raise "require(" + pre.inspect + ") is " + (any ? "" : "not ") + "empty in C, the other way in Ruby" unless any == !sub.empty?
      sub.each do |sk, sv|
        skl = sk.bytesize
        sp = Rusp::ParamsNative.rusp_pa_sub_find(a, al, pre, pl, sk, skl)
        raise "require(" + pre.inspect + ")[" + sk.inspect + "] missing" if sp < 0
        sg = Rusp::Params.arena_value(a, sp)
        raise "require(" + pre.inspect + ")[" + sk.inspect + "]: C " + sg.inspect + ", Ruby " + sv.inspect unless sg == sv
      end
    end
    fz_arena_keys(a).each { |k| raise "arena key not in the table: " + k.inspect unless rt.key?(k) }
    # Content-Type classification against Request#content_type's reading
    ct = Rusp::ParamsNative.rusp_pa_ctype(body, 0, bl)
    if ct >= 0
      t = Rusp::Request.text(body.dup.strip).split(";").first.to_s.strip
      want = t == "application/x-www-form-urlencoded" ? 1 : t == "application/json" ? 2 : t == "multipart/form-data" ? 3 : 0
      raise "content type " + body.inspect + ": C " + ct.to_s + ", Ruby " + want.to_s unless ct == want
    end
  end

  # Routes for the route target: nested resources, a glob, constraints,
  # three segments (the Hash path), HEAD falling back to GET.
  $fz_router = Rusp::Router.new.draw do
    resources :posts do
      resources :comments
      member { post :publish }
    end
    get "/files/*path", to: "files#show"
    get "/n/:id", to: "n#show", constraints: { id: /\\A\\d+\\z/ }
    get "/n/:slug", to: "n#slug"
    get "/a/:x/b/:y/c/:z", to: "a#show"
    get "/u/:name", to: "u#show"
    namespace :admin do
      resources :users, only: [:show, :update]
    end
  end
  FZ_VERBS = ["GET", "POST", "HEAD", "PATCH", "PUT", "DELETE", "OPTIONS", "PURGE"]

  # Router#dynamic_match (RouteNative's trie, offsets read through the
  # request) against Router#dynamic_route (the Ruby walk): the same route
  # and the same path params, on every verb.
  def fz_route(data)
    path = data.start_with?("/") ? data : "/".b + data
    q = path.byteindex("?")
    path = path.byteslice(0, q).to_s if q # (the router sees Request#path: no query string)
    FZ_VERBS.each do |verb|
      rp = Rusp::Params.table
      req = Rusp::Request.new(verb, path, "HTTP/1.1", "".b, 0, 0, "".b, true)
      # (a segment constraint's regexp raises on bytes that are not UTF-8:
      # then both must raise)
      want = nil
      werr = false
      begin
        want = $fz_router.dynamic_route(verb, path, rp)
      rescue ArgumentError
        werr = true
      end
      got = nil
      gerr = false
      begin
        got = $fz_router.dynamic_match(verb, path, req)
      rescue ArgumentError
        gerr = true
      end
      raise verb + " " + path.inspect + ": raised " + (gerr ? "in C's path only" : "in Ruby's only") if werr != gerr
      next if werr
      if want.nil? || got.nil?
        raise verb + " " + path.inspect + ": C and Ruby disagree on whether a route matches" unless want.nil? && got.nil?
        next
      end
      raise verb + " " + path.inspect + ": C chose " + got.to_s + ", Ruby " + want.to_s unless got.equal?(want)
      rp.each do |k, v|
        one = req.rusp_path_param(k) # (from the offsets: no Hash yet)
        raise verb + " " + path.inspect + ": " + k + " is " + one.inspect + ", Ruby " + v.inspect unless one == v
      end
      gp = req.path_params || Rusp::Params.table
      raise verb + " " + path.inspect + ": path params C " + gp.inspect + ", Ruby " + rp.inspect unless gp == rp
    end
  end

  def fz_cookies(data)
    head = ("GET / HTTP/1.1\\r\\nHost: t\\r\\nCookie: ".b + data.gsub("\\r", "").gsub("\\n", "") + "\\r\\n\\r\\n".b)
    r = Rusp::Parser.new(70_000, 1024).parse(head, 0)
    return if r.nil?
    c = Rusp::Cookies.new(r, Rusp::Response.new)
    c.jar.each { |k, v| k.bytesize + v.to_s.bytesize }
    c.signed_get("theme")
    c.encrypted_get("_rusp_session")
    Rusp::Session.new(c).data
    Rusp.decrypt_message(data.dup.force_encoding(Encoding::UTF_8), "cookie:x")
  end

  $fz_cable_c = Rusp::CableScanner.new
  $fz_cable_rb = Rusp::CableScanner.new
  $fz_cable_view = Rusp::CableData.new
  $fz_cable_ws = Rusp::WsNative.rusp_ws_loop(-1, 1 << 20)

  def fz_cable(data)
    b = IO::Buffer.new(data.bytesize + 8)
    b.set_string(data, 0)
    sc = Rusp::CableScanner.new
    sc.message(b, 0, data.bytesize)
    # The C scanner against the Ruby one, with key tables that persist
    # across messages (their indices must stay in step).
    ca = $fz_cable_c
    cr = $fz_cable_rb
    r1 = ca.message(b, 0, data.bytesize)
    r2 = cr.message_rb(b, 0, data.bytesize)
    ct = r1 ? ca.table(b) : Rusp::CableScanner.table
    if r1 != r2 || (r1 && (ct != cr.data || ca.action != cr.action || ca.id_off != cr.id_off || ca.id_len != cr.id_len))
      raise "cable scanners disagree: C " + r1.to_s + " " + ct.inspect + " / Ruby " + r2.to_s + " " + cr.data.inspect
    end
    if r1
      # The view an action gets: the same Hash, and the JSON of it.
      v = $fz_cable_view
      v.rusp_view(b, ca.tok, $fz_cable_ws)
      raise "cable view disagrees: " + v.rusp_hash.inspect + " / " + ct.inspect if v.rusp_hash != ct
      raise "cable view JSON disagrees: " + v.rusp_json + " / " + JSON.generate(ct) if v.rusp_json != JSON.generate(ct)
      ct.each { |k, x| raise "cable view [] disagrees on " + k if v[k] != x }
      v.rusp_end
    end
    if data.bytesize >= 4
      Rusp::WS.unmask(b, 0, 4, data.bytesize - 4)
    end
    begin
      Rusp::JSON.parse_untrusted(data)
    rescue JSON::ParserError
      nil
    end
  end

  # Each handshake parser on the input (with its message type forced, so
  # most inputs reach the parser); only Rusp::TLS::Error may come out.
  def fz_tls(data)
    return if data.bytesize < 1
    rest = data.byteslice(1, data.bytesize - 1).to_s
    begin
      h = Rusp::TLS.parse_server_hello("\x02".b + rest)
      h.random.bytesize + h.key.bytesize + h.cookie.bytesize + h.session_id.bytesize
    rescue Rusp::TLS::Error
      nil
    end
    begin
      k = Rusp::TLS.parse_key_exchange("\x0c".b + rest)
      k.point.bytesize + k.params.bytesize + k.sig.bytesize
    rescue Rusp::TLS::Error
      nil
    end
    begin
      Rusp::TLS.parse_certificates("\x0b".b + rest, false).each { |c| c.public_key }
    rescue Rusp::TLS::Error, Rusp::X509::Error
      nil
    end
    begin
      Rusp::TLS.parse_certificates("\x0b".b + rest, true).size
    rescue Rusp::TLS::Error, Rusp::X509::Error
      nil
    end
  end

  # Incoming webhook signatures (Stripe-Signature, X-Hub-Signature-256,
  # generic HMAC headers) and the SendGrid ingress's ECDSA path: DER
  # signatures and public keys straight from request headers.
  $fz_sg_key = Rusp::X509.public_key(Rusp::X509.der(Base64.strict_decode64("MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEli8JoR1uB6Pr9yRzddJBE8pr9lM0AoTWFDhbrjwTCrPRmPthZIYMG15gDlTGu18X8qxWogmfjhvlCzXDQoHvwg==")))

  def fz_webhook(data)
    h = data.dup.force_encoding(Encoding::UTF_8)
    Rusp::Webhook.stripe_valid?("body", h, "secret", now: 1_700_000_000)
    Rusp::Webhook.github_valid?("body", h, "secret")
    Rusp::Webhook.hmac_valid?("secret", "body", h, encoding: "base64")
    Rusp::Webhook.hmac_valid?("secret", "body", h, encoding: "base64url", algorithm: "sha512", prefix: "v1=")
    Rusp::Webhook.signed_payload_valid?("secret", "body", h, h, "sha1", "hex", "", "{timestamp}.{body}", 300, 1_700_000_000, true)
    Rusp::X509.verify($fz_sg_key, Rusp::X509::ECDSA, Rusp::X509::SHA256, "1700000000body", data)
    begin
      k = Rusp::X509.public_key(Rusp::X509.der(data))
      Rusp::X509.verify(k, Rusp::X509::ECDSA, Rusp::X509::SHA256, "m", data) unless k.rsa?
    rescue Rusp::X509::Error
      nil
    end
  end

  # P-256: a scalar (32 bytes) and a peer point (the rest); a valid
  # result must agree both ways.
  def fz_p256(data)
    priv = data.byteslice(0, 32).to_s
    peer = data.byteslice(32, data.bytesize < 32 ? 0 : data.bytesize - 32).to_s
    pub = Rusp::P256.public_key(priv)
    s = Rusp::P256.shared(priv, peer)
    return if s.nil? || pub.nil?
    raise "shared secret of the wrong size" unless s.bytesize == 32
  end

  # A Google key file (JSON) and the RSA private keys in it (PEM, PKCS #8
  # and PKCS #1 DER): only GoogleAuth::Error / RSA::Error may come out; a
  # key that parses signs (or refuses with RSA::Error), never crashes.
  def fz_gcp_key(data)
    begin
      c = Rusp::GoogleAuth.parse_credentials(data.dup.force_encoding(Encoding::UTF_8))
      fz_rsa_sign(Rusp::RSA::PrivateKey.from_pem(c[3]))
    rescue Rusp::GoogleAuth::Error, Rusp::RSA::Error
      nil
    end
    begin
      fz_rsa_sign(Rusp::RSA::PrivateKey.from_pem(data.dup.force_encoding(Encoding::UTF_8)))
    rescue Rusp::RSA::Error
      nil
    end
    begin
      fz_rsa_sign(Rusp::RSA::PrivateKey.from_der(data))
    rescue Rusp::RSA::Error
      nil
    end
  end

  def fz_rsa_sign(k)
    s = k.sign_pkcs1(Rusp::RSA::SHA256, "fuzz")
    raise "signature of the wrong size" unless s.bytesize == k.size
  end

  # The Redis reply parser, fed the input whole and in random pieces:
  # both must give the same replies (or the same ProtocolError).
  def fz_resp_walk(v, depth)
    raise "reply nested deeper than the parser allows" if depth > 40
    if v.is_a?(Array)
      v.each { |x| fz_resp_walk(x, depth + 1) }
    elsif v.is_a?(Hash)
      v.each { |k, x| k.bytesize + fz_resp_walk(x, depth + 1).to_s.size }
    elsif v.is_a?(String)
      v.bytesize
    end
    0
  end

  # The replies of data fed in pieces of `piece` bytes (0: whole), as
  # one binary String (error texts may hold any bytes).
  def fz_resp_all(data, piece)
    pr = Rusp::Redis::Parser.new(1_000_000)
    out = "".b
    off = 0
    n = data.bytesize
    begin
      while off < n
        len = piece <= 0 ? n : piece
        len = n - off if off + len > n
        pr.feed(data.byteslice(off, len).to_s)
        off += len
        k = 0
        while pr.read_one
          v = pr.value
          fz_resp_walk(v, 0)
          fz_resp_dump(v, out)
          out << "|".b
          k += 1
          raise "parser never stops answering" if k > 100_000
        end
      end
    rescue Rusp::Redis::ProtocolError
      nil
    end
    out
  end

  # A reply as bytes, every kind tagged (to compare two parses).
  def fz_resp_dump(v, out)
    if v.is_a?(Array)
      out << "[".b
      v.each { |x| fz_resp_dump(x, out) }
      out << "]".b
    elsif v.is_a?(Hash)
      out << "{".b
      v.each do |k, x|
        out << "s".b << k.bytesize.to_s.b << ":".b << k.b
        fz_resp_dump(x, out)
      end
      out << "}".b
    elsif v.is_a?(String)
      out << "s".b << v.bytesize.to_s.b << ":".b << v.b
    elsif v.is_a?(Rusp::Redis::CommandError)
      out << "e".b << v.message.to_s.b << ";".b
    elsif v.nil?
      out << "n".b
    elsif v == true
      out << "t".b
    elsif v == false
      out << "f".b
    else
      out << "v".b << v.to_s.b << ";".b
    end
    nil
  end

  def fz_resp(data)
    whole = fz_resp_all(data, 0)
    parts = fz_resp_all(data, 1 + fz_rand(7))
    # a ProtocolError may come earlier or later when fed in pieces (a
    # malformed line is seen once complete), but every reply before it agrees
    raise "whole and piecewise parses disagree" unless whole.start_with?(parts) || parts.start_with?(whole)
  end

  # A hostile server's run of RESP3 attributes (4 bytes each): it
  # recursed without a depth limit, a native stack overflow (the process
  # gone). It must end in a ProtocolError.
  def fz_resp_attributes
    pr = Rusp::Redis::Parser.new(1_000_000)
    pr.feed(("|0\r\n" * 400_000).b + "+OK\r\n".b)
    begin
      pr.read_one
      raise "a run of 400,000 attributes parsed"
    rescue Rusp::Redis::ProtocolError
      nil
    end
  end

  def fz_run(target, corpus, iters)
    fz_resp_attributes if target == "resp"
    i = 0
    while i < iters
      base = corpus[fz_rand(corpus.size)]
      data = fz_rand(10) == 0 ? base : fz_mutate(base, corpus)
      begin
        case target
        when "http" then fz_http(data)
        when "json" then fz_json(data)
        when "multipart" then fz_multipart(data)
        when "query" then fz_query(data)
        when "params-json" then fz_params(data, 2)
        when "params-form" then fz_params(data, 1)
        when "route" then fz_route(data)
        when "cookies" then fz_cookies(data)
        when "cable" then fz_cable(data)
        when "tls" then fz_tls(data)
        when "p256" then fz_p256(data)
        when "resp" then fz_resp(data)
        when "webhook" then fz_webhook(data)
        when "gcp_key" then fz_gcp_key(data)
        end
      rescue StandardError => e
        fz_fail(target, data, e)
      end
      i += 1
    end
  end

  # One connection to a fake server and a few statements; anything a
  # broken server can cause must surface as an exception, never a crash.
  def fz_db(kind, port, iters)
    i = 0
    odd = 0
    ok = 0
    while i < iters
      cfg = Rusp::DBConfig.new
      url = (kind == "pg" ? "postgres://u:pw@127.0.0.1:" : "mysql2://u:pw@127.0.0.1:") + port.to_s + "/db"
      url += "?get_server_public_key=true&allow_cleartext_password=true&connect_timeout=2&read_timeout=2"
      Rusp::DBConfig.merge_url(cfg, url)
      c = nil
      begin
        c = kind == "pg" ? Rusp::PG::Connection.new(cfg) : Rusp::MySQL::Connection.new(cfg)
        c.execute("SELECT a, b FROM t", [])
        c.execute("SELECT a FROM t WHERE id = ?", [i])
        c.execute("SELECT 1", [])
        ok += 1
      rescue Rusp::ConnectionNotEstablished, Rusp::SQLiteError
        nil
      rescue StandardError => e
        odd += 1
        puts "UNEXPECTED " + kind + ": " + e.class.name.to_s + ": " + e.message.to_s[0, 160] + " at " + (e.backtrace || [""]).first(3).join(" | ") if odd <= 20
      end
      begin
        c.shut if c
      rescue StandardError
        nil
      end
      i += 1
    end
    puts "db " + kind + ": " + iters.to_s + " sessions (" + ok.to_s + " ran every statement), " + odd.to_s + " unexpected exceptions"
    $fz_bad += odd
  end

  target = ARGV[0].to_s
  fz_seed(ARGV[1].to_i)
  iters = ARGV[2].to_i
  corpora = {
    "http" => #{lit(CORPUS["http"])}, "json" => #{lit(CORPUS["json"])}, "multipart" => #{lit(CORPUS["multipart"])},
    "query" => #{lit(CORPUS["query"])}, "cookies" => #{lit(CORPUS["cookies"])}, "cable" => #{lit(CORPUS["cable"])},
    "params-json" => #{lit(CORPUS["params-json"])}, "params-form" => #{lit(CORPUS["params-form"])},
    "route" => #{lit(CORPUS["route"])},
    "tls" => #{lit(CORPUS["tls"])}, "p256" => #{lit(CORPUS["p256"])},
    "resp" => #{lit(CORPUS["resp"])},
    "webhook" => #{lit(CORPUS["webhook"])},
    "gcp_key" => #{lit(CORPUS["gcp_key"])}
  }
  if target == "pg" || target == "mysql"
    fz_db(target, ARGV[3].to_i, iters)
  else
    fz_run(target, corpora[target], iters)
    puts target + ": " + iters.to_s + " inputs, " + $fz_bad.to_s + " unexpected"
  end
  exit($fz_bad == 0 ? 0 : 1)
RUBY
driver = driver.sub("      r.accept_formats_safe if false\n", "")
src = File.join(BUILD, "driver.rb")
File.write(src, driver)
bin = File.join(BUILD, ASAN ? "driver_asan" : "driver")
sqlite = File.join(ROOT, "build/sqlite/librusp_sqlite3.a")
system("sh", File.join(ROOT, "vendor/sqlite/build.sh"), out: File::NULL) unless File.exist?(sqlite)
log = File.join(BUILD, "compile.log")
t0 = Time.now
if ASAN
  # Spinel's C, compiled with the sanitizers (its runtime archive as is).
  csrc = File.join(BUILD, "driver.c")
  ok = system(SPINEL, src, "-c", "-o", csrc, "--force", out: log, err: log)
  abort "fuzz: spinel -c failed:\n" + File.read(log).lines.last(20).join unless ok
  ing = IO.popen([SPINEL, src, "--print-build"], err: File::NULL, &:read).lines.map(&:strip)
  cflags = ing.grep(/\Acflag /).map { |l| l.split(" ", 2)[1] }.reject { |f| f.start_with?("-O") }
  incs = ing.grep(/\Ainclude /).map { |l| "-I" + l.split(" ", 2)[1] }
  defs = ing.grep(/\Adefine /).map { |l| l.split(" ", 2)[1] }
  rt = ing.grep(/\Aruntime /).map { |l| l.split(" ", 2)[1] }
  # (the static SQLite archive is linked by path: -lrusp_sqlite3 would pick the dylib)
  libs = ing.grep(/\Alib /).map { |l| l.split(" ", 2)[1] }.reject { |l| l.include?("rusp_sqlite3") }
  # Stack redzones off: Spinel raises with longjmp from its runtime (not
  # instrumented), which leaves stale stack poison behind and makes ASan
  # report overflows in later, innocent frames. Heap checks (every buffer
  # the C fragments write), UBSan and use-after-free stay on.
  cmd = ["cc", "-O1", "-g", "-fno-omit-frame-pointer", "-fsanitize=address,undefined", "-fno-sanitize-recover=undefined",
         "-mllvm", "-asan-stack=0",
         *cflags, *incs, *defs, csrc, *rt, sqlite, *libs, "-o", bin]
  ok = system(*cmd, out: log, err: log)
  abort "fuzz: the ASan build failed:\n" + File.read(log).lines.last(30).join unless ok
else
  ok = system(SPINEL, src, "-o", bin, "--link", sqlite, out: log, err: log)
  abort "fuzz: compiling the driver failed:\n" + File.read(log).lines.reject { |l| l.include?("warning: inline RBS") }.last(30).join unless ok
end
puts "compiled the driver in #{(Time.now - t0).round(1)}s"

# ---- fake database servers (CRuby) ----------------------------------------------------

# Answers every connection with a mutated transcript of a valid session
# (FUZZ_DB_CLEAN=1: the valid transcript itself, to check the harness).
CLEAN = ENV["FUZZ_DB_CLEAN"] == "1"

class FakeDB
  attr_reader :port

  def initialize(kind, seed)
    @kind = kind
    @rng = Random.new(seed)
    @srv = TCPServer.new("127.0.0.1", 0)
    @port = @srv.addr[1]
    @thread = Thread.new { serve }
  end

  def stop
    @srv.close rescue nil
    @thread.kill
  end

  def serve
    loop do
      c = @srv.accept
      Thread.new(c, @rng.rand(1 << 30)) do |s, seed|
        session(s, Random.new(seed))
      rescue StandardError
        nil
      ensure
        s.close rescue nil
      end
    end
  rescue IOError, SystemCallError
    nil
  end

  def mutate(bytes, rng)
    b = bytes.b
    return b if CLEAN || rng.rand(3) > 0 # most messages intact, so sessions get deep
    rng.rand(1..4).times do
      next if b.empty?
      i = rng.rand(b.bytesize)
      case rng.rand(6)
      when 0 then b.setbyte(i, rng.rand(256))
      when 1 then b = b.byteslice(0, i)
      when 2 then b.insert(i, [rng.rand(1 << 32)].pack("N"))
      when 3 then b.insert(i, ["\xff\xff\xff\xff", "\x7f\xff\xff\xff", "\x00\x00\x00\x00", "\xfe\xff\xff\xff\xff\xff\xff\xff\xff", "\xfc\xff\xff"].sample(random: rng).b)
      when 4 then b << b.byteslice(i, rng.rand(1..40)).to_s * rng.rand(1..5)
      else b.setbyte(i, b.getbyte(i) ^ (1 << rng.rand(8)))
      end
    end
    b
  end

  def session(s, rng)
    @kind == "pg" ? pg(s, rng) : mysql(s, rng)
  end

  # PostgreSQL: startup -> auth -> params -> ready; queries -> rows.
  def pgmsg(t, body)
    t + [body.bytesize + 4].pack("N") + body
  end

  def pg(s, rng)
    return unless IO.select([s], nil, nil, 0.3)
    s.readpartial(4096)
    auth = [pgmsg("R", [0].pack("N")), pgmsg("R", [3].pack("N")), pgmsg("R", [5].pack("N") + "salt"),
            pgmsg("R", [10].pack("N") + "SCRAM-SHA-256\0\0")].sample(random: rng)
    s.write(mutate(auth, rng))
    if auth.getbyte(8) != 0 || auth.bytesize > 9
      return unless IO.select([s], nil, nil, 0.3)
      s.readpartial(4096) rescue return
      s.write(mutate(pgmsg("R", [0].pack("N")), rng)) if rng.rand(3) > 0
    end
    s.write(mutate(pgmsg("S", "server_version\x0016.1\x00") + pgmsg("K", [42, 7].pack("NN")) + pgmsg("Z", "I"), rng))
    6.times do
      break unless IO.select([s], nil, nil, 0.3)
      got = (s.readpartial(65_536) rescue break)
      cols = [["a", 23], ["b", 25]]
      nparams = got.scan(/\$\d+/).uniq.size
      rd = [cols.size].pack("n") + cols.map { |n, oid| n + "\0" + [0, 0, oid, -1, -1, 0].pack("Nnnnnn").byteslice(0, 18) }.join
      rows = Array.new(rng.rand(0..3)) do
        vals = ["123", "hello"].map { |v| [v.bytesize].pack("N") + v }
        pgmsg("D", [2].pack("n") + vals.join)
      end
      reply = if got.include?("P".b) && got.include?("D".b) && !got.include?("B".b)
                # Parse + Describe: ParameterDescription and RowDescription
                pgmsg("1", "") + pgmsg("t", [nparams].pack("n") + ([23].pack("N") * nparams)) + pgmsg("T", rd) + pgmsg("Z", "I")
              else
                pgmsg("2", "") + rows.join + pgmsg("C", "SELECT 1\0") + pgmsg("Z", "I")
              end
      reply = pgmsg("E", "SERROR\0C42601\0Msyntax\0\0") + pgmsg("Z", "I") if rng.rand(8) == 0
      s.write(mutate(reply, rng))
    end
  end

  # MySQL: handshake v10 -> auth result -> COM_QUERY/STMT replies.
  def mypkt(seq, body)
    [body.bytesize].pack("V").byteslice(0, 3) + seq.chr + body
  end

  def lenenc(s)
    (s.bytesize < 251 ? s.bytesize.chr : "\xfc".b + [s.bytesize].pack("v")) + s
  end

  def mysql(s, rng)
    scramble = "abcdefghij0123456789"
    plugin = rng.rand(2) == 0 ? "caching_sha2_password" : "mysql_native_password"
    caps = 0xffffffff & ~0x800 & ~0x20 # no SSL, no compression
    hs = "\x0a8.0.0-fake\x00".b + [7].pack("V") + scramble[0, 8] + "\0" + [caps & 0xffff].pack("v") + "\x21" +
         [2].pack("v") + [caps >> 16].pack("v") + "\x15" + ("\0" * 10) + scramble[8, 12] + "\0" + plugin + "\0"
    s.write(mutate(mypkt(0, hs), rng))
    return unless IO.select([s], nil, nil, 0.3)
    s.readpartial(4096) rescue return
    ok = "\x00\x00\x00\x02\x00\x00\x00".b
    case rng.rand(5)
    when 0 then s.write(mutate(mypkt(2, "\x01\x03".b) + mypkt(3, ok), rng)) # fast auth
    when 1
      s.write(mutate(mypkt(2, "\xfe".b + "mysql_native_password\0" + scramble + "\0"), rng))
      return unless IO.select([s], nil, nil, 0.3)
      s.readpartial(4096) rescue return
      s.write(mutate(mypkt(4, ok), rng))
    when 2 then s.write(mutate(mypkt(2, "\xff\x15\x04#28000Access denied".b), rng))
    else s.write(mutate(mypkt(2, ok), rng))
    end
    8.times do
      break unless IO.select([s], nil, nil, 0.3)
      got = (s.readpartial(65_536) rescue break)
      cmd = got.getbyte(4)
      col = lenenc("def") + lenenc("db") + lenenc("t") + lenenc("t") + lenenc("a") + lenenc("a") +
            "\x0c\x21\x00\x0b\x00\x00\x00\x03\x00\x00\x00\x00".b
      reply = if cmd == 0x16 # COM_STMT_PREPARE
                mypkt(1, "\x00".b + [1].pack("V") + [1].pack("v") + [1].pack("v") + "\x00\x00\x00".b) + mypkt(2, col) + mypkt(3, col)
              elsif cmd == 0x17 # COM_STMT_EXECUTE: a binary row
                mypkt(1, "\x01".b) + mypkt(2, col) + mypkt(3, "\x00\x00".b + [rng.rand(1 << 31)].pack("V")) + mypkt(4, "\xfe\x00\x00\x02\x00".b)
              elsif cmd == 0x1b # COM_SET_OPTION
                mypkt(1, "\xfe\x00\x00\x02\x00".b)
              else
                rows = Array.new(rng.rand(0..3)) { |k| mypkt(3 + k, lenenc((k * 7).to_s)) }
                mypkt(1, "\x01".b) + mypkt(2, col) + rows.join + mypkt(3 + rows.size, "\xfe\x00\x00\x02\x00".b)
              end
      reply = mypkt(1, "\xff\x28\x04#42000syntax".b) if rng.rand(8) == 0
      s.write(mutate(reply, rng))
    end
  end
end

# ---- run ----------------------------------------------------------------------------------

failed = []
TARGETS.each_with_index do |t, i|
  seed = SEED + i * 7919
  db = nil
  args = [bin, t, seed.to_s]
  limit = 600
  if t == "pg" || t == "mysql"
    db = FakeDB.new(t, seed)
    args += [DB_ITERS.to_s, db.port.to_s]
  else
    args << ITERS.to_s
  end
  t0 = Time.now
  out = +""
  status = nil
  begin
    Timeout.timeout(limit) do
      IO.popen({ "RUSP_ENV" => "test", "ASAN_OPTIONS" => "detect_leaks=0" }, args, err: [:child, :out]) do |io|
        out << io.read.to_s.scrub("?") # (a failing input may be echoed in a message)
      end
      status = $?
    end
  rescue Timeout::Error
    failed << "#{t}: hung (no exit after #{limit}s)"
  end
  db&.stop
  last = out.lines.last.to_s.strip
  puts "  #{t}: #{last} (#{(Time.now - t0).round(1)}s)"
  out.lines.grep(/UNEXPECTED|ERROR: AddressSanitizer|runtime error:/).first(5).each { |l| puts "    " + l.strip }
  if status && !status.success?
    why = status.signaled? ? "signal #{status.termsig}" : "exit #{status.exitstatus}"
    failed << "#{t}: #{why}"
    File.write(File.join(BUILD, "#{t}.log"), out)
  end
end
if failed.empty?
  puts "parser fuzz: no failures (seed #{SEED})"
else
  puts "parser fuzz FAILED (seed #{SEED}):", failed.map { |f| "  " + f }
  exit 1
end
