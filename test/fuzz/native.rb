# Fuzzer for the C fragments that parse untrusted bytes, each extracted from
# its Ruby file and compiled on its own with AddressSanitizer and UBSan (no
# Spinel runtime in the way; stack checks included), driven by
# test/fuzz/native_harness.c: a mutation loop over the seeds below, every
# input in a buffer of exactly its size.
#
#   head    HttpGuard.rusp_head_parse / rusp_head_valid (request heads)
#   cable   CableNative.rusp_cable_scan, rusp_ws_unmask (WebSocket input)
#   pg      PGNative.rusp_pg_rows + the rusp_rr_* result store
#           (a hostile PostgreSQL server or proxy)
#   mysql   MyNative.rusp_my_cols / rusp_my_rows + rusp_rr_* (MySQL)
#   ws      WsNative's frame parser and tables (WebSocket input, the
#           subscriptions and streams it drives)
#   escape  Escape's in-place writers (html, JSON strings, Escape.int_into)
#   rsa     RSA's private operation (rusp_rsa_private: CRT, blinding, the
#           check) on mutated keys, messages and blinding pairs
#   params  ParamsNative.rusp_pa_build and the arena readers (request
#           bodies and query strings decoded for Params)
#   route   RouteNative.rusp_rt_match (request paths against a route trie)
#   wshs    WsNative.rusp_ws_hs (WebSocket upgrade requests answered in C)
#   wsdata  a message's data re-emitted as JSON from its bytes, and the
#           subscribe lookup by identifier (WsNative)
#   filter  Telemetry's secret filter (rusp_tm_filter: every log line goes
#           through it), also from four threads at once
#
#   ruby test/fuzz/native.rb                        # every target, FUZZ_NATIVE_ITERS each
#   FUZZ_NATIVE_ITERS=5000000 FUZZ_SEED=7 ruby test/fuzz/native.rb pg mysql
#
# A failing input is written to build/fuzz/native/fail-<target>-<n>.bin;
# replay it with `build/fuzz/native/native_harness TARGET 0 0 FILE` (every
# seed runs once unmutated before the mutation loop).
require "fileutils"

ROOT = File.expand_path("../..", __dir__)
DIR = File.join(ROOT, "build/fuzz/native")
ITERS = (ENV["FUZZ_NATIVE_ITERS"] || 300_000).to_i
# (each RSA input is a few private-key operations under ASan)
RSA_ITERS = (ENV["FUZZ_NATIVE_RSA_ITERS"] || 1500).to_i
# (each WebSocket input is a socket's whole life in chunks, up to 70 KB of frames)
WS_ITERS = (ENV["FUZZ_NATIVE_WS_ITERS"] || 100_000).to_i
SEED = (ENV["FUZZ_SEED"] || rand(1 << 30)).to_i
TARGETS = ARGV.empty? ? %w[head cable ws wshs wsdata pg mysql escape rsa params route filter] : ARGV.dup
$stdout.sync = true
FileUtils.mkdir_p(DIR)

# ---- the fragments, as Spinel compiles them ------------------------------------

# The first `ffi_source` heredoc (<<-C or <<~C) at or after `marker` in
# `file`: indentation removed, and (an unquoted heredoc) its doubled
# backslashes undone.
def fragment(file, marker = nil)
  src = File.read(File.join(ROOT, file))
  from = marker ? (src.index(marker) or abort("native fuzz: #{marker} not in #{file}")) : 0
  m = src.match(/ffi_source <<[~-]('?)C'?\n(.*?)\n    C\n/m, from) or abort("native fuzz: no C fragment in #{file}")
  c = m[2].gsub(/^      /, "")
  m[1] == "'" ? c : c.gsub("\\\\", "\\")
end

def write_frag(name, c)
  File.write(File.join(DIR, name), c)
end

write_frag("frag_guard.c", fragment("lib/rusp/security/http_guard.rb"))
write_frag("frag_cable.c", fragment("lib/rusp/cable/cable.rb", "module CableNative"))
write_frag("frag_pg.c", fragment("gems/rusp_pg/postgresql.rb", "module PGNative"))
write_frag("frag_my.c", fragment("gems/rusp_mysql/mysql.rb", "module MyNative"))
write_frag("frag_escape.c", fragment("lib/rusp/view/escape.rb"))
write_frag("frag_rsa.c", fragment("lib/rusp/crypto/rsa.rb", "module RSA"))
write_frag("frag_ws.c", fragment("lib/rusp/cable/sockets.rb", "module WsNative"))
write_frag("frag_digest.c", fragment("lib/rusp/crypto/digest.rb"))
write_frag("frag_params.c", fragment("lib/rusp/server/params.rb", "module ParamsNative"))
write_frag("frag_route.c", fragment("lib/rusp/routing/router.rb", "module RouteNative"))
write_frag("frag_tm.c", fragment("lib/rusp/telemetry/native.rb"))
# The result store only (the rest of the SQLite binding needs sqlite3).
sq = fragment("lib/rusp/record/adapters/sqlite.rb", "module SQLite")
a = sq.index("typedef struct { int64_t v; int64_t off;") or abort("native fuzz: no rusp_rr_cell in sqlite.rb")
b = sq.index("/* Cells appended straight to an output buffer") or abort("native fuzz: no end of rusp_rr_* in sqlite.rb")
rr = sq[a...b]
# (rusp_rr_capture copies a SQLite statement's row into a store: it needs
# sqlite3, so the fragment leaves it out)
c0 = rr.index("/* The query cache's rows (Record.rusp_rows_of)") or abort("native fuzz: no rusp_rr_capture in sqlite.rb")
c1 = rr.index("/* Reads the store from its first row again") or abort("native fuzz: no rusp_rr_rewind in sqlite.rb")
write_frag("frag_rr.c", "#include <stdint.h>\n#include <string.h>\n#include <stdlib.h>\n" + rr[0...c0] + rr[c1..])
FileUtils.cp(File.join(__dir__, "native_harness.c"), DIR)

# ---- seeds ---------------------------------------------------------------------

SEEDS = Hash.new { |h, k| h[k] = [] }

SEEDS["head"] = [
  "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
  "GET /posts?a=1 HTTP/1.1\r\nHost: example.com:8080\r\nAccept: text/html\r\nCookie: a=1; b=2\r\n\r\n",
  "POST /p HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 7\r\n\r\na=1&b=2",
  "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\nX-A:\tv\t \r\n\r\n5\r\nhello\r\n0\r\n\r\n",
  "GET /a HTTP/1.0\r\n\r\nGET /b HTTP/1.1\r\nConnection: close\r\n\r\n",
  "\r\n\r\n", "GET\r\n\r\n", "GET / HTTP/1.1\r\n x: folded\r\n\r\n", "GET / HTTP/1.1\r\nBad Name: v\r\n\r\n",
  "GET / HTTP/1.1\r\nHost: a\r\nhOsT: b\r\n\r\n", "GET / HTTP/1.1\r\nX: a\nY: b\r\n\r\n", "GET / HTTP/1.1\r\nX: a\rY: b\r\n\r\n", "GET  /  HTTP/1.1 \r\nx:\r\n\r\n",
  "GET / HTTP/1.1\r\n" + (1..120).map { |i| "X-#{i}: #{i}\r\n" }.join + "\r\n",
  "GET /ws HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
]

# byte 0: the body kind (0 none, 1 urlencoded, 2 JSON); byte 1: where the
# body ends and the query string begins (a fraction of the rest)
SEEDS["params"] = [
  "\x02\xff{\"article\":{\"title\":\"Hi \\u00e9\\n\",\"body\":\"x\",\"author_id\":1,\"published\":true}}",
  "\x02\xc0{\"a\":{\"b\":{\"c\":[1,2,{\"d\":null}]},\"e\":-0,\"f\":1.5e10,\"g\":\"\\ud83d\\ude00\"},\"a[b]\":2} /* c */page=3&q=a+b",
  "\x02\xff{\"p\":{\"t\":1,\"x]\":2},\"p[t]\":3,\"\":{\"k\":\"v\"},\"d\":1,\"d\":2}",
  "\x02\xff{\"a\":1,\"a\":{\"b\":1},\"n\":12345678901234567890123,\"s\":\"\\u0000null\"} // x",
  "\x01\x80post%5Btitle%5D=Hi&post%5Btags%5D%5B%5D=1&post%5Btags%5D%5B%5D=2&x=%00null&&=&y=%E2%9C%93a=1&b=%zz&c",
  "\x01\xffa=%ff&b=%C0%80&c=%ED%A0%80&d=%F4%90%80%80&e=+%2B+",
  "\x00\x00page=3&per=20&sort[by]=name&sort[dir]=asc",
  " application/json ; charset=utf-8",
  "\x02\xff" + "{\"a\":" * 120 + "1" + "}" * 120
]

# byte 0: the verb; the rest: the path
SEEDS["route"] = [
  "\x00/posts/42", "\x00/posts/42/comments/7", "\x03/posts/42", "\x01/x", "\x00/files/a/b/c.txt", "\x00/a/1/b/2/c/3",
  "\x05/posts/42/", "\x00//posts", "\x00/" + "a/" * 200, "\x07/posts/1", "\x08/posts/1"
]

SEEDS["cable"] = [
  "{\"command\":\"message\",\"identifier\":\"{\\\"channel\\\":\\\"ChatChannel\\\",\\\"room\\\":\\\"a\\\"}\",\"data\":\"{\\\"action\\\":\\\"speak\\\",\\\"body\\\":\\\"hi\\\",\\\"n\\\":5,\\\"t\\\":true,\\\"f\\\":false,\\\"z\\\":null}\"}",
  "{\"identifier\":\"{\\\"channel\\\":\\\"X\\\"}\",\"command\":\"message\",\"data\":\"{}\"}",
  "{ \"data\" : \"{ \\\"action\\\" : \\\"a\\\" , \\\"x\\\" : -9223372036854775807 }\" , \"command\":\"message\",\"identifier\":\"i\\u0041\\n\"}",
  "{\"command\":\"message\",\"identifier\":\"i\",\"data\":\"{" + (1..70).map { |i| "\\\"k#{i}\\\":#{i}" }.join(",") + "}\"}",
  "{\"command\":\"subscribe\",\"identifier\":\"{\\\"channel\\\":\\\"X\\\"}\"}"
]

def pgmsg(t, body)
  t + [body.bytesize + 4].pack("N") + body
end

def drow(vals)
  pgmsg("D", [vals.size].pack("n") + vals.map { |v| v.nil? ? [-1].pack("N") : [v.bytesize].pack("N") + v }.join)
end

# pg seeds: a column count, its kinds (PG::K_*), then a backend stream.
pgk = ->(kinds) { [kinds.size].pack("C") + kinds.pack("C*") }
SEEDS["pg"] = [
  pgk.([1, 0]) + pgmsg("2", "") + drow(["123", "hello"]) + drow(["-9", nil]) + pgmsg("C", "SELECT 2\0") + pgmsg("Z", "I"),
  pgk.([5, 5, 4, 3]) + pgmsg("2", "") + drow(["\\x41424344", "a\\\\b\\001\\377c", "12.5", "t"]) +
    drow(["\\x4", "\\", "NaN", "f"]) + drow(["", "\\12", "-123456789012345678", "x"]) + pgmsg("C", "SELECT 3\0") + pgmsg("Z", "T"),
  pgk.([2, 1]) + pgmsg("1", "") + pgmsg("2", "") + pgmsg("N", "SNOTICE\0Mhi\0\0") + drow(["1.5e10", "99999999999999999999"]) +
    pgmsg("C", "INSERT 0 12345\0") + pgmsg("Z", "E"),
  pgk.([0]) + pgmsg("2", "") + pgmsg("E", "SERROR\0C42601\0Msyntax\0\0") + pgmsg("Z", "I"),
  pgk.([]) + pgmsg("2", "") + pgmsg("n", "") + pgmsg("C", "UPDATE 99999999999999999999999999\0") + pgmsg("Z", "I"),
  pgk.([1]) + pgmsg("2", "") + drow(["1"]) + drow(["1", "2", "3"]) + drow([]) + pgmsg("C", "DELETE 3\0") + pgmsg("Z", "I")
]

def mypkt(seq, body)
  [body.bytesize].pack("V").byteslice(0, 3) + seq.chr + body
end

def lenenc(s)
  (s.bytesize < 251 ? s.bytesize.chr : "\xfc".b + [s.bytesize].pack("v")) + s
end

def mycol(name, type, flags = 0, cs = 33)
  lenenc("def") + lenenc("db") + lenenc("t") + lenenc("t") + lenenc(name) + lenenc(name) +
    "\x0c".b + [cs].pack("v") + [255].pack("V") + type.chr + [flags].pack("v") + "\x00\x00\x00".b
end

def bin_row(cells)
  n = cells.size
  bm = "\x00".b * ((n + 7 + 2) / 8)
  body = "".b
  cells.each_with_index do |c, i|
    if c.nil?
      bit = i + 2
      bm.setbyte(bit / 8, bm.getbyte(bit / 8) | (1 << (bit % 8)))
    else
      body << c.b
    end
  end
  "\x00".b + bm + body
end

EOF_PKT = "\xfe\x00\x00\x02\x00".b
OK_END = "\xfe\x05\x07\x02\x00\x00\x00".b
# mysql seeds: a column count, an EOF flag, the column definitions, rows, the end.
mys = lambda do |cols, rows, eof = 1, fin = EOF_PKT|
  s = [cols.size, eof].pack("CC")
  seq = 2
  cols.each { |c| s << mypkt(seq, c); seq += 1 }
  (s << mypkt(seq, EOF_PKT); seq += 1) if eof == 1
  rows.each { |r| s << mypkt(seq, r); seq += 1 }
  s << mypkt(seq, fin)
end
date = [2024].pack("v") + [12, 24].pack("CC")
dtm = date + [13, 14, 15].pack("CCC") + [123_456].pack("V")
tim = [1].pack("C") + [3].pack("V") + [4, 5, 6].pack("CCC") + [7].pack("V")
SEEDS["mysql"] = [
  mys.([mycol("id", 8), mycol("name", 253)], [bin_row([[42].pack("q<"), lenenc("hello")]), bin_row([[-1].pack("q<"), nil])]),
  mys.([mycol("a", 3), mycol("b", 2, 0x20), mycol("c", 1), mycol("d", 5), mycol("e", 13)],
       [bin_row([[-5].pack("l<"), [65_535].pack("v"), "\xff".b, [1.5].pack("E"), [2024].pack("v")])], 0, OK_END),
  mys.([mycol("d", 10), mycol("t", 12), mycol("ts", 7), mycol("tm", 11)],
       [bin_row([date.bytesize.chr + date, dtm.bytesize.chr + dtm, "\x00".b, tim.bytesize.chr + tim]),
        bin_row(["\x00".b, (date + "\x01\x02\x03").bytesize.chr + date + "\x01\x02\x03", nil, "\x08".b + tim[0, 8]])]),
  mys.([mycol("x", 246), mycol("y", 0), mycol("b", 16, 0, 63), mycol("blob", 252, 0, 63), mycol("j", 245)],
       [bin_row([lenenc("12.50"), lenenc("7"), lenenc("\x01\x02"), "\xfc".b + [300].pack("v") + ("z" * 300), lenenc("{}")])]),
  mys.([mycol("f", 4)], [bin_row([[1.5].pack("e")])]),
  mys.([mycol("big", 253)], [bin_row(["\xfe".b + [5].pack("q<") + "abcde"])]),
  mys.([], [], 1), mys.([mycol("n\0ul", 253)], [bin_row([lenenc("v")])]),
  # regression: an 8-byte length of 2^63 - 1 (p + l overflowed past the
  # bounds check; memchr then read the whole address space)
  mys.([mycol("x", 246)], [bin_row(["\xfe".b + [0x7fff_ffff_ffff_ffff].pack("q<") + "12"])]),
  mys.([mycol("x", 253)], [bin_row(["\xfe".b + [0x7fff_ffff_ffff_fff0].pack("q<") + "12"])])
]

# Client frames (masked), as a stock client sends them: messages, fragments,
# control frames, the three length forms; then a few broken ones.
def wsf(op, payload, fin: true, mask: true, key: [1, 2, 3, 4])
  p = payload.b
  n = p.bytesize
  h = [(fin ? 0x80 : 0) | op].pack("C")
  m = mask ? 0x80 : 0
  h << (n < 126 ? [m | n].pack("C") : n < 65_536 ? [m | 126, n].pack("Cn") : [m | 127, n].pack("CQ>"))
  return h + p unless mask
  h + key.pack("C4") + p.bytes.each_with_index.map { |b, i| b ^ key[i % 4] }.pack("C*")
end
WS_MSG = "{\"command\":\"message\",\"identifier\":\"{\\\"channel\\\":\\\"A\\\"}\",\"data\":\"{\\\"action\\\":\\\"echo\\\",\\\"n\\\":1}\"}"
SEEDS["ws"] = [
  wsf(1, WS_MSG) * 3,
  wsf(1, "x" * 200) + wsf(1, "y" * 70_000),
  wsf(1, "{\"a\":", fin: false) + wsf(9, "ping") + wsf(0, "1}", fin: true) + wsf(10, ""),
  wsf(2, "\x00\x01binary") + wsf(8, "\x03\xE8bye"),
  wsf(1, "unmasked", mask: false),
  wsf(0, "orphan continuation"),
  wsf(9, "p" * 126),
  wsf(1, "a", fin: false) + wsf(1, "b"),
  "\x81\xFF\x00\x00\x00\x01\x00\x00\x00\x00".b,
  wsf(1, "\xFF\xFE invalid utf-8".b) + wsf(1, "") + wsf(1, "z" * 125) + wsf(1, "q" * 126)
]

WS_KEY = "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"
SEEDS["wshs"] = [
  "GET /cable HTTP/1.1\r\nHost: example.com:8080\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n#{WS_KEY}Sec-WebSocket-Protocol: actioncable-v1-json, actioncable-unsupported\r\nOrigin: http://example.com:8080\r\nCookie: a=1; b=2\r\n\r\n",
  "GET /c2?token=abc HTTP/1.1\r\nhost: X\r\nupgrade: WebSocket\r\nconnection: keep-alive, Upgrade\r\n#{WS_KEY}origin: HTTPS://x/\r\nx-a:\tv\t\r\n\r\n",
  "GET /cable HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n#{WS_KEY}Origin: http://evil.example\r\nHost: good.example\r\n\r\n",
  "GET /cable HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n#{WS_KEY}Content-Length: 0\r\n\r\n",
  "GET /cable HTTP/1.1\r\nUpgrade: websocket\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n#{WS_KEY}\r\n",
  "GET /cable HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: #{"k" * 300}\r\nSec-WebSocket-Version: 13\r\n\r\n",
  "GET /cable HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n#{WS_KEY}\r\n\x81\x85abcd" + "hello",
  "GET /cable HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n#{WS_KEY}" + (1..130).map { |i| "X-#{i}: #{i}\r\n" }.join + "\r\n",
  "GET /cable HTTP/1.0\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n#{WS_KEY}\r\n",
  "GET /cable HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n#{WS_KEY} x: folded\r\n\r\n",
  "GET /cable HTTP/1.1\r\nHost: x\r\nX-Forwarded-Proto: https, http\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n#{WS_KEY}Origin: https://x\r\n\r\n",
  "GET /cable HTTP/1.1\r\nHost: x\r\nX-Forwarded-Proto: http\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n#{WS_KEY}Origin: https://x\r\n\r\n"
]
SEEDS["wsdata"] = SEEDS["cable"] + [
  "{\"command\":\"message\",\"identifier\":\"{\\\"channel\\\":\\\"A\\\"}\",\"data\":\"{\\\"action\\\":\\\"echo\\\",\\\"body\\\":\\\"<b>&amp;\\\",\\\"id\\\":-0,\\\"t\\\":9223372036854775807,\\\"id\\\":2}\"}",
  "{\"command\":\"message\",\"identifier\":\"x\",\"data\":\"{\\\"action\\\":1}\"}",
  "{\"command\":\"subscribe\",\"identifier\":\"{\\\"channel\\\":\\\"A\\\"}\"}",
  "{\"identifier\":\"{\\\"channel\\\":\\\"B\\\"}\",\"command\":\"subscribe\"}"
] + [7, 8, 9, 15, 16, 17, 31, 64].map do |k|
  # strings around the 8-byte steps of the scanners, a < > & at either end
  body = "<" + "x" * k + "&" + "y" * (k / 2) + ">"
  "{\"command\":\"message\",\"identifier\":\"{\\\"channel\\\":\\\"A\\\"}\",\"data\":\"{\\\"action\\\":\\\"echo\\\",\\\"#{"k" * k}\\\":\\\"#{body}\\\",\\\"id\\\":#{k}}\"}"
end

SEEDS["escape"] = [
  "plain ascii text without specials, long enough for the 16-byte loop",
  "<script>alert('x')</script> & \"quoted\" \u2028 line \u2029 sep",
  "\x00\x01\x1f\x7f\\\"\n\r\t\b\f\xe2\x80\xa8\xe2\x80\xe2\x80\xa9\xe2", "&&&&&&&&&&&&&&&&&&&&&&&&&&&&&&&&&&&&<<<<<<<<<<",
  "caf\u00e9 \u2603 \xff\xfe invalid utf-8 \xc3", ("a" * 15) + "<" + ("b" * 17) + "'"
]

SEEDS["filter"] = [
  "GET /users?user[password]=hunter2&user[name]=ann&token=abc -> 302 (3ms) [rid]",
  "POST /login?user%5Bpassword%5D=pw&remember=1 -> 200",
  "{\"accessToken\":\"abc\",\"clientSecret\":\"x\",\"api_key\": \"k\"}",
  "Authorization: Bearer abc.def\r\nCookie: _rusp_session=xyz; theme=dark\r\nX-Api-Key: k\r\n",
  "ActiveRecord error: password_digest can't be blank (secret=\"s3\", passwd='p')",
  "tokenizer=1 AuthorizationNotPerformed: isPasswordValid=true signature=ab%2F",
  "q=x\u0000y&otp: 123456, private_key=-----BEGIN"
]

# rsa seeds: real keys packed as RSA::PrivateKey packs them, a message < n
# and random bytes; and the same with every field's bytes disturbed below.
require "openssl"
def rsa_seed(bits, rng)
  k = OpenSSL::PKey::RSA.new(bits)
  strip = ->(bn) { s = bn.to_s(2); s = s.byteslice(1, s.bytesize - 1) while s.bytesize > 1 && s.getbyte(0).zero?; s }
  fields = [k.n, k.e, k.p, k.q, k.dmp1, k.dmq1, k.iqmp].map { |x| strip.(x) }
  packed = fields.map { |f| [f.bytesize].pack("N") + f }.join
  nb = fields[0].bytesize
  [packed.bytesize].pack("N") + packed + "\x00".b + rng.bytes(nb - 1) + rng.bytes(nb)
end
rng = Random.new(SEED)
SEEDS["rsa"] = [rsa_seed(1024, rng), rsa_seed(1024, rng), rsa_seed(1536, rng), rsa_seed(2048, rng)]

FileUtils.rm_rf(File.join(DIR, "seeds"))
TARGETS.each do |t|
  d = File.join(DIR, "seeds", t)
  FileUtils.mkdir_p(d)
  SEEDS[t].each_with_index { |s, i| File.binwrite(File.join(d, "#{i}.bin"), s.b) }
end

# ---- build and run ---------------------------------------------------------------

Dir.chdir(DIR)
cc = ENV["CC"] || "cc"
flags = %w[-O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=undefined -Wno-unused-function]
log = File.join(DIR, "compile.log")
system(cc, *flags, "native_harness.c", "-o", "native_harness", out: log, err: log) ||
  abort("native fuzz: compiling the harness failed:\n" + File.read(log).lines.last(30).join)
env = { "ASAN_OPTIONS" => "detect_leaks=0:abort_on_error=1" }
puts "native fuzz: seed #{SEED}, #{ITERS} inputs per target, ASan+UBSan"
failed = []
FileUtils.rm_f(Dir.glob(File.join(DIR, "fail-*.bin")))
TARGETS.each_with_index do |t, i|
  tlog = File.join(DIR, "#{t}.log")
  t0 = Time.now
  ok = system(env, "./native_harness", t, (t == "rsa" ? RSA_ITERS : t == "ws" ? WS_ITERS : ITERS).to_s, (SEED + i * 7919).to_s, *Dir.glob("seeds/#{t}/*").sort, out: tlog, err: tlog)
  lines = File.read(tlog).lines
  puts "  #{lines.last.to_s.strip} (#{(Time.now - t0).round(1)}s)"
  bad = lines.grep(/ERROR|runtime error|FAILED CHECK|SUMMARY/)
  next if ok && bad.empty?
  puts bad.first(8).map { |l| "    " + l }.join
  failed << t
end
abort "native fuzz FAILED (seed #{SEED}): #{failed.join(", ")}; see #{DIR}/<target>.log" unless failed.empty?
puts "native fuzz: no failures (seed #{SEED})"
