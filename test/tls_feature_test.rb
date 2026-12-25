# Facet's TLS 1.3 and 1.2 client (lib/facet/net/tls.rb, x509.rb, x25519.rb, p256.rb), the HTTP
# client over it, and the mailer's STARTTLS, against local servers that
# use a throwaway CA made here (CRuby's OpenSSL is only the other side of
# the wire and the certificate factory):
#
# - handshakes with AES-128-GCM and AES-256-GCM, RSA and ECDSA (P-256,
#   P-384) server keys, an intermediate CA, RSA-PSS and ECDSA certificate
#   signatures, an IP-address certificate;
# - TLS 1.2 servers: ECDHE-RSA and ECDHE-ECDSA with AES-128/256-GCM, X25519
#   and P-256, PKCS #1 v1.5 and PSS ServerKeyExchange signatures, with and
#   without the extended master secret; TLS 1.3 with P-256 after a
#   HelloRetryRequest; P-256 ECDH against OpenSSL;
# - refusals: an expired certificate, a wrong host, an untrusted
#   (self-signed) server, a missing intermediate, a CA certificate without
#   the CA flag, TLS 1.2 servers with only CBC, RSA key exchange or DHE,
#   TLS 1.1, a downgrade (a man in the middle stripping TLS 1.3) and a
#   tampered ServerKeyExchange;
# - Facet::HTTP.get over https (1.3 and 1.2), and SMTP STARTTLS delivery
#   (TLS 1.3 and a 1.2-only server; plus a server
#   whose certificate does not verify, which must not get the message);
# - with FACET_TLS_NETWORK=1, a few public HTTPS sites (skipped otherwise).
#
#   ruby test/tls_feature_test.rb
require "minitest/autorun"
require "openssl"
require "socket"
require "tmpdir"
require "timeout"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
SPINEL = ENV["SPINEL"] || File.join(Dir.home, "spinel-src-dl/spinel/spinel")
BASE = (ENV["FACET_TEST_PORT"] || (7600 + rand(100))).to_i
DIR = Dir.mktmpdir("facet-tls")
BIN = File.join(ROOT, "build/tls_client")

module PKI
  NOW = Time.now

  def self.cert(cn, key, issuer: nil, issuer_key: nil, ca: false, san: nil, digest: "SHA256",
                not_before: NOW - 3600, not_after: NOW + 86_400 * 30, ca_flag: ca)
    c = OpenSSL::X509::Certificate.new
    c.version = 2
    c.serial = rand(2**62)
    c.subject = OpenSSL::X509::Name.parse("/CN=#{cn}")
    c.issuer = issuer ? issuer.subject : c.subject
    c.public_key = key
    c.not_before = not_before
    c.not_after = not_after
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = c
    ef.issuer_certificate = issuer || c
    if ca
      c.add_extension(ef.create_extension("basicConstraints", ca_flag ? "CA:TRUE" : "CA:FALSE", true))
      c.add_extension(ef.create_extension("keyUsage", "keyCertSign,cRLSign", true))
    else
      c.add_extension(ef.create_extension("basicConstraints", "CA:FALSE", false))
      c.add_extension(ef.create_extension("keyUsage", "digitalSignature,keyEncipherment", true))
      c.add_extension(ef.create_extension("extendedKeyUsage", "serverAuth", false))
      c.add_extension(ef.create_extension("subjectAltName", san, false)) if san
    end
    c.sign(issuer_key || key, OpenSSL::Digest.new(digest))
    c
  end

  ROOT_KEY = OpenSSL::PKey::RSA.new(2048)
  ROOT = cert("Facet TLS Test Root", ROOT_KEY, ca: true)
  ROOT_EC_KEY = OpenSSL::PKey::EC.generate("secp384r1")
  ROOT_EC = cert("Facet TLS Test Root EC", ROOT_EC_KEY, ca: true, digest: "SHA384")
  INTER_KEY = OpenSSL::PKey::EC.generate("prime256v1")
  INTER = cert("Facet TLS Test Intermediate", INTER_KEY, issuer: ROOT, issuer_key: ROOT_KEY, ca: true)
  SAN = "DNS:localhost,DNS:*.facet.test,IP:127.0.0.1"
  LEAF_KEY = OpenSSL::PKey::RSA.new(2048)
  LEAF = cert("localhost", LEAF_KEY, issuer: INTER, issuer_key: INTER_KEY, san: SAN)
  LEAF_EC_KEY = OpenSSL::PKey::EC.generate("prime256v1")
  LEAF_EC = cert("localhost", LEAF_EC_KEY, issuer: ROOT_EC, issuer_key: ROOT_EC_KEY, san: SAN, digest: "SHA384")
  LEAF_384_KEY = OpenSSL::PKey::EC.generate("secp384r1")
  LEAF_384 = cert("localhost", LEAF_384_KEY, issuer: ROOT, issuer_key: ROOT_KEY, san: SAN, digest: "SHA512")
  EXPIRED = cert("localhost", LEAF_KEY, issuer: ROOT, issuer_key: ROOT_KEY, san: SAN,
                 not_before: NOW - 86_400 * 400, not_after: NOW - 86_400 * 30)
  WRONG = cert("other.example", LEAF_KEY, issuer: ROOT, issuer_key: ROOT_KEY, san: "DNS:other.example")
  SELF_KEY = OpenSSL::PKey::RSA.new(2048)
  SELF = cert("localhost", SELF_KEY, san: SAN)
  NOTCA_KEY = OpenSSL::PKey::RSA.new(2048)
  NOTCA = cert("Not A CA", NOTCA_KEY, issuer: ROOT, issuer_key: ROOT_KEY, ca: true, ca_flag: false)
  UNDER_NOTCA = cert("localhost", LEAF_KEY, issuer: NOTCA, issuer_key: NOTCA_KEY, san: SAN)

  # Nine "CA" certificates with one name and one key: each verifies under
  # every other, so a naive path search tries every ordering of them.
  LOOP_KEY = OpenSSL::PKey::EC.generate("prime256v1")
  LOOP_SEED = cert("Loop CA", LOOP_KEY, ca: true)
  LOOP = Array.new(9) { cert("Loop CA", LOOP_KEY, issuer: LOOP_SEED, issuer_key: LOOP_KEY, ca: true) }
  UNDER_LOOP = cert("localhost", LEAF_KEY, issuer: LOOP_SEED, issuer_key: LOOP_KEY, san: SAN)

  BUNDLE = File.join(DIR, "roots.pem")
  File.write(BUNDLE, ROOT.to_pem + ROOT_EC.to_pem)
end

# A server context (OpenSSL is only the other side of the wire).
def make_ctx(cert, key, chain: [], suites: nil, max: OpenSSL::SSL::TLS1_3_VERSION, min: OpenSSL::SSL::TLS1_2_VERSION,
             ciphers: nil, groups: nil, sigalgs: nil, seclevel: nil, no_ems: false)
  ctx = OpenSSL::SSL::SSLContext.new
  ctx.security_level = seclevel if seclevel
  ctx.cert = cert
  ctx.key = key
  ctx.extra_chain_cert = chain unless chain.empty?
  ctx.min_version = min
  ctx.max_version = max
  ctx.ciphersuites = suites if suites
  ctx.ciphers = ciphers if ciphers
  ctx.groups = groups if groups
  ctx.sigalgs = sigalgs if sigalgs
  ctx.options |= 1 if no_ems # SSL_OP_NO_EXTENDED_MASTER_SECRET
  ctx
end

# A TLS server on `port` answering every request with a small HTTP
# response; the context comes from `pick` for each connection, and each
# handshake runs on a thread of its own (a client that gives up halfway
# must not hold up the next one).
def tls_server(port, pick)
  tcp = TCPServer.new("127.0.0.1", port)
  Thread.new do
    loop do
      raw = begin
        tcp.accept
      rescue SystemCallError, IOError
        break
      end
      Thread.new(raw, pick.call) do |r, ctx|
        c = OpenSSL::SSL::SSLSocket.new(r, ctx)
        c.sync_close = true
        begin
          c.accept
          c.gets
          nil while (h = c.gets) && h != "\r\n"
          body = "hello over #{c.cipher[0]}"
          c.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        rescue StandardError
          nil
        ensure
          c.close rescue nil
        end
      end
    end
  end
  tcp
end

PORTS = {}
def server(name, *args, **kw)
  PORTS[name] = BASE + PORTS.size
  ctx = make_ctx(*args, **kw)
  tls_server(PORTS[name], -> { ctx })
end

server(:chain, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER])
server(:aes256, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], suites: "TLS_AES_256_GCM_SHA384")
server(:aes128, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], suites: "TLS_AES_128_GCM_SHA256")
server(:ec, PKI::LEAF_EC, PKI::LEAF_EC_KEY)
server(:ec384, PKI::LEAF_384, PKI::LEAF_384_KEY)
server(:expired, PKI::EXPIRED, PKI::LEAF_KEY)
server(:wrong, PKI::WRONG, PKI::LEAF_KEY)
server(:self, PKI::SELF, PKI::SELF_KEY)
server(:nochain, PKI::LEAF, PKI::LEAF_KEY)
server(:notca, PKI::UNDER_NOTCA, PKI::LEAF_KEY, chain: [PKI::NOTCA])

# One port for the many TLS 1.2 / HelloRetryRequest variants (the suite's
# ports are few): a test picks the server's configuration (DYN[:ctx])
# before it connects; the tests run one at a time.
TLS12 = OpenSSL::SSL::TLS1_2_VERSION
TLS13 = OpenSSL::SSL::TLS1_3_VERSION
DYN_CTX = {}
def dyn(name, *args, **kw) = DYN_CTX[name] = make_ctx(*args, **kw)
dyn(:tls12, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], max: TLS12)
dyn(:tls12_aes256, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], max: TLS12, ciphers: "ECDHE-RSA-AES256-GCM-SHA384")
dyn(:tls12_ec_aes256, PKI::LEAF_EC, PKI::LEAF_EC_KEY, max: TLS12, ciphers: "ECDHE-ECDSA-AES256-GCM-SHA384")
dyn(:tls12_p256, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], max: TLS12, groups: "P-256")
dyn(:tls12_ec, PKI::LEAF_EC, PKI::LEAF_EC_KEY, max: TLS12)
dyn(:tls12_ec384, PKI::LEAF_384, PKI::LEAF_384_KEY, max: TLS12, groups: "P-256")
dyn(:tls12_pkcs1, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], max: TLS12, sigalgs: "RSA+SHA384")
dyn(:tls12_pss, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], max: TLS12, sigalgs: "RSA-PSS+SHA256")
dyn(:tls12_noems, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], max: TLS12, no_ems: true)
dyn(:tls12_expired, PKI::EXPIRED, PKI::LEAF_KEY, max: TLS12)
dyn(:tls12_cbc, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], max: TLS12, ciphers: "ECDHE-RSA-AES128-SHA256:ECDHE-RSA-AES128-SHA")
dyn(:tls12_rsakx, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], max: TLS12, ciphers: "AES128-GCM-SHA256:AES256-GCM-SHA384")
dyn(:tls12_ffdhe, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], max: TLS12, ciphers: "DHE-RSA-AES128-GCM-SHA256")
dyn(:tls11, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], min: OpenSSL::SSL::TLS1_1_VERSION, max: OpenSSL::SSL::TLS1_1_VERSION,
    ciphers: "ECDHE-RSA-AES128-SHA:@SECLEVEL=0", seclevel: 0)
dyn(:tls12_p384kx, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], max: TLS12, groups: "P-384")
# TLS 1.3 without X25519: a HelloRetryRequest for P-256 (or P-384, refused)
dyn(:tls13_p256, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], min: TLS13, groups: "P-256")
dyn(:tls13_p256_ec, PKI::LEAF_EC, PKI::LEAF_EC_KEY, min: TLS13, groups: "P-256:X448")
dyn(:tls13_p384kx, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER], min: TLS13, groups: "P-384")
dyn(:tls13, PKI::LEAF, PKI::LEAF_KEY, chain: [PKI::INTER])
DYN = { ctx: DYN_CTX[:tls12] }
PORTS[:dyn] = BASE + PORTS.size
tls_server(PORTS[:dyn], -> { DYN[:ctx] })

# A man in the middle in front of the DYN server, editing records:
#   :downgrade  removes supported_versions from the ClientHello, so a
#               TLS 1.3 server answers with TLS 1.2 (and the RFC 8446
#               downgrade marker in its random);
#   :bad_ske    flips a bit of the ServerKeyExchange signature.
module MITM
  MODE = { mode: :downgrade }

  def self.record(io)
    h = io.read(5)
    return nil if h.nil? || h.bytesize < 5
    body = io.read(h.unpack1("@3n")) || "".b
    h + body
  end

  def self.strip_versions(rec)
    b = rec.byteslice(5..)
    hs = b.byteslice(4..)
    i = 2 + 32
    i += 1 + hs.getbyte(i)
    i += 2 + hs.unpack1("@#{i}n")
    i += 1 + hs.getbyte(i)
    head = hs.byteslice(0, i)
    exts = hs.byteslice(i + 2..)
    out = "".b
    j = 0
    while j < exts.bytesize
      t, l = exts.unpack("@#{j}nn")
      out << exts.byteslice(j, 4 + l) unless t == 43
      j += 4 + l
    end
    nhs = head + [out.bytesize].pack("n") + out
    msg = "\x01".b + [nhs.bytesize].pack("N").byteslice(1, 3) + nhs
    rec.byteslice(0, 3) + [msg.bytesize].pack("n") + msg
  end

  def self.flip_ske(rec)
    return rec unless rec.getbyte(0) == 22
    b = rec.byteslice(5..).dup
    i = 0
    while i + 4 <= b.bytesize
      t = b.getbyte(i)
      n = (b.getbyte(i + 1) << 16) | (b.getbyte(i + 2) << 8) | b.getbyte(i + 3)
      if t == 12 && i + 4 + n <= b.bytesize
        k = i + 4 + n - 10
        b.setbyte(k, b.getbyte(k) ^ 0x01)
      end
      i += 4 + n
    end
    rec.byteslice(0, 5) + b
  end

  def self.serve(port, upstream)
    tcp = TCPServer.new("127.0.0.1", port)
    Thread.new do
      loop do
        c = tcp.accept rescue break
        Thread.new(c, MODE[:mode]) do |cl, mode|
          up = TCPSocket.new("127.0.0.1", upstream)
          begin
            first = record(cl)
            next if first.nil?
            up.write(mode == :downgrade ? strip_versions(first) : first)
            Thread.new do
              while (r = record(cl))
                up.write(r)
              end
            rescue StandardError
              nil
            ensure
              up.close rescue nil # the client gave up: so does the server
            end
            while (r = record(up))
              cl.write(mode == :bad_ske ? flip_ske(r) : r)
            end
          rescue StandardError
            nil
          ensure
            cl.close rescue nil
            up.close rescue nil
          end
        end
      end
    end
    tcp
  end
end
PORTS[:mitm] = BASE + PORTS.size
MITM.serve(PORTS[:mitm], PORTS[:dyn])
server(:loop, PKI::UNDER_LOOP, PKI::LEAF_KEY, chain: PKI::LOOP)

# A small SMTP server with STARTTLS; what it received, per connection.
SMTP_LOG = Queue.new
def smtp_server(port, cert, key, chain, offer_tls = true, tls12: false)
  ctx = OpenSSL::SSL::SSLContext.new
  ctx.cert = cert
  ctx.key = key
  ctx.extra_chain_cert = chain unless chain.empty?
  ctx.min_version = tls12 ? OpenSSL::SSL::TLS1_2_VERSION : OpenSSL::SSL::TLS1_3_VERSION
  ctx.max_version = OpenSSL::SSL::TLS1_2_VERSION if tls12
  tcp = TCPServer.new("127.0.0.1", port)
  Thread.new do
    loop do
      c = tcp.accept rescue break
      Thread.new(c) do |raw|
        io = raw
        got = { tls: false, data: +"", auth: nil }
        begin
          io.write("220 test ESMTP\r\n")
          while (line = io.gets)
            cmd = line.strip
            case cmd
            when /\AEHLO/i
              io.write(got[:tls] || !offer_tls ? "250-test\r\n250 AUTH PLAIN\r\n" : "250-test\r\n250-STARTTLS\r\n250 AUTH PLAIN\r\n")
            when /\ASTARTTLS/i
              io.write("220 go ahead\r\n")
              s = OpenSSL::SSL::SSLSocket.new(raw, ctx)
              s.sync_close = true
              s.accept
              io = s
              got[:tls] = true
            when /\AAUTH PLAIN (.*)/i
              got[:auth] = Regexp.last_match(1).unpack1("m").split("\0")
              io.write("235 ok\r\n")
            when /\ADATA/i
              io.write("354 go\r\n")
              while (l = io.gets) && l != ".\r\n"
                got[:data] << l
              end
              io.write("250 queued\r\n")
            when /\AQUIT/i
              io.write("221 bye\r\n")
              break
            else
              io.write("250 ok\r\n")
            end
          end
        rescue StandardError => e
          got[:error] = e.message
        ensure
          SMTP_LOG << got
          io.close rescue nil
        end
      end
    end
  end
  tcp
end
PORTS[:smtp] = BASE + PORTS.size
smtp_server(PORTS[:smtp], PKI::LEAF, PKI::LEAF_KEY, [PKI::INTER])
PORTS[:smtp_bad] = BASE + PORTS.size
smtp_server(PORTS[:smtp_bad], PKI::SELF, PKI::SELF_KEY, [])
# STARTTLS stripped (as a man in the middle would): no STARTTLS in EHLO.
PORTS[:smtp_plain] = BASE + PORTS.size
smtp_server(PORTS[:smtp_plain], PKI::LEAF, PKI::LEAF_KEY, [PKI::INTER], false)
# An SMTP server whose STARTTLS only speaks TLS 1.2
PORTS[:smtp12] = BASE + PORTS.size
smtp_server(PORTS[:smtp12], PKI::LEAF, PKI::LEAF_KEY, [PKI::INTER], tls12: true)

# The Spinel-compiled client: raw TLS, Facet::HTTP, and the mailer.
src = File.join(ROOT, "build/tls_client.rb")
FileUtils.mkdir_p(File.dirname(src))
File.write(src, <<~RUBY)
  require_relative #{File.join(ROOT, "lib/facet").dump}
  require_relative #{File.join(ROOT, "lib/facet/record/base").dump}
  require_relative #{File.join(ROOT, "lib/facet/jobs/jobs").dump}
  require_relative #{File.join(ROOT, "lib/facet/mailer/mailer").dump}
  require_relative #{File.join(ROOT, "lib/facet/net/http_client").dump}
  cmd = ARGV[0].to_s
  begin
    if cmd == "tls"
      sock = Facet::TCPClient.connect(ARGV[1].to_s, ARGV[2].to_i, 10.0)
      begin
        tls = Facet::TLS::Connection.handshake(sock, ARGV[3].to_s, Facet::TLS.trust_store)
        tls.write("GET / HTTP/1.1\\r\\nHost: " + ARGV[3].to_s + "\\r\\nConnection: close\\r\\n\\r\\n")
        out = "".b
        while (c = tls.read_some)
          out << c
        end
        tls.close
        puts "OK " + out.lines.first.to_s.strip + " | " + out.split("\\r\\n\\r\\n", 2)[1].to_s + " | TLS " + (tls.version == 0x0304 ? "1.3" : "1.2")
      ensure
        sock.close
      end
    elsif cmd == "p256"
      priv = [ARGV[1].to_s].pack("H*")
      peer = [ARGV[2].to_s].pack("H*")
      puts "OK " + Facet::P256.public_key(priv).to_s.unpack1("H*") + " " + Facet::P256.shared(priv, peer).to_s.unpack1("H*")
    elsif cmd == "get"
      r = Facet::HTTP.get(ARGV[1].to_s, timeout: 10)
      puts "OK " + r.status.to_s + " " + r.body
    elsif cmd == "smtp"
      Facet::Mailer.smtp(Facet::Message.new("app@example.com", "ada@example.com", "Hi", "Hello over TLS", "text/plain"))
      puts "OK sent"
    elsif cmd == "smtp_inject"
      Facet::Mailer.smtp(Facet::Message.new("app@example.com", "ada@example.com>\r\nRCPT TO:<eve@example.com", "Hi", "x", "text/plain"))
      puts "OK sent"
    elsif cmd == "subject_inject"
      Facet::Message.new("app@example.com", "ada@example.com", "Hi\r\nBcc: eve@example.com", "x", "text/plain")
      puts "OK built"
    end
  rescue ArgumentError => e
    puts "ERROR " + e.message
  rescue Facet::TLS::Error, Facet::HTTP::Error, Facet::Error, Facet::Net::Error => e
    puts "ERROR " + e.message
  end
RUBY
sqlite = File.join(ROOT, "build/sqlite/libfacet_sqlite3.a")
system("sh", File.join(ROOT, "vendor/sqlite/build.sh"), out: File::NULL) unless File.exist?(sqlite)
FileUtils.rm_f(BIN)
log = File.join(DIR, "compile.log")
unless system(SPINEL, src, "-o", BIN, "--link", sqlite, out: log, err: log)
  abort "tls_feature_test: compiling the client failed:\n" + File.read(log).lines.last(30).join
end

class TLSFeatureTest < Minitest::Test
  def client(*args, env: {})
    out = IO.popen({ "SSL_CERT_FILE" => PKI::BUNDLE }.merge(env), [BIN, *args.map(&:to_s)], err: [:child, :out], &:read)
    out.force_encoding(Encoding::UTF_8).scrub.strip
  end

  # The port of a named server (a DYN configuration is selected first).
  def port(name)
    return PORTS[name] unless DYN_CTX.key?(name)
    DYN[:ctx] = DYN_CTX[name]
    PORTS[:dyn]
  end

  def tls(name, host = "localhost", env: {})
    client("tls", "127.0.0.1", port(name), host, env: env)
  end

  # Through the man in the middle, in front of DYN configuration `name`.
  def mitm(mode, name)
    DYN[:ctx] = DYN_CTX[name]
    MITM::MODE[:mode] = mode
    client("tls", "127.0.0.1", PORTS[:mitm], "localhost")
  end

  def test_handshake_through_an_intermediate_rsa_leaf
    out = tls(:chain)
    assert_match(/\AOK HTTP\/1.1 200 OK \| hello over TLS_AES_/, out)
  end

  def test_both_aes_gcm_suites
    assert_equal "OK HTTP/1.1 200 OK | hello over TLS_AES_256_GCM_SHA384 | TLS 1.3", tls(:aes256)
    assert_equal "OK HTTP/1.1 200 OK | hello over TLS_AES_128_GCM_SHA256 | TLS 1.3", tls(:aes128)
  end

  def test_ecdsa_leaves
    assert_match(/\AOK .*hello over/, tls(:ec))
    assert_match(/\AOK .*hello over/, tls(:ec384))
  end

  def test_ip_address_and_wildcard_names
    assert_match(/\AOK /, client("tls", "127.0.0.1", PORTS[:chain], "127.0.0.1"))
    assert_match(/\AOK /, tls(:chain, "api.facet.test"))
    assert_match(/\AERROR certificate verify failed: certificate is for/, tls(:chain, "a.b.facet.test"))
  end

  def test_expired_certificate_is_refused
    assert_match(/\AERROR certificate verify failed: certificate expired/, tls(:expired))
  end

  def test_wrong_host_is_refused
    assert_match(/\AERROR certificate verify failed: certificate is for other.example, not localhost/, tls(:wrong))
  end

  # The path search tried every ordering of the server's certificates
  # (nine that all sign each other: ~a million signature checks, a CPU
  # attack from any server the app contacts); now each chain gets a budget.
  def test_certificate_loops_are_cut_short
    t = Time.now
    assert_match(/\AERROR certificate verify failed: certificate chain too complex/, tls(:loop))
    assert_operator Time.now - t, :<, 5
  end

  def test_untrusted_and_incomplete_chains_are_refused
    assert_match(/\AERROR certificate verify failed: unable to get local issuer certificate/, tls(:self))
    assert_match(/\AERROR certificate verify failed: unable to get local issuer certificate/, tls(:nochain))
    assert_match(/\AERROR certificate verify failed: Not A CA is not a CA/, tls(:notca))
    # the right chain, but a trust store without its root
    other = File.join(DIR, "other.pem")
    File.write(other, PKI::ROOT_EC.to_pem)
    assert_match(/\AERROR certificate verify failed/, client("tls", "127.0.0.1", PORTS[:chain], "localhost", env: { "SSL_CERT_FILE" => other }))
  end

  # TLS 1.2: ECDHE (X25519 or P-256) with AES-GCM, RSA and ECDSA
  # certificates, every signature scheme of the ServerKeyExchange.
  def test_tls_1_2_servers
    assert_equal "OK HTTP/1.1 200 OK | hello over ECDHE-RSA-AES128-GCM-SHA256 | TLS 1.2", tls(:tls12)
    assert_equal "OK HTTP/1.1 200 OK | hello over ECDHE-RSA-AES256-GCM-SHA384 | TLS 1.2", tls(:tls12_aes256)
    assert_equal "OK HTTP/1.1 200 OK | hello over ECDHE-ECDSA-AES256-GCM-SHA384 | TLS 1.2", tls(:tls12_ec_aes256)
    assert_match(/\AOK HTTP\/1.1 200 OK \| hello over ECDHE-RSA-AES(128|256)-GCM-SHA(256|384) \| TLS 1.2\z/, tls(:tls12_p256))
    assert_match(/\AOK .*hello over ECDHE-ECDSA-AES(128|256)-GCM-SHA(256|384) \| TLS 1.2\z/, tls(:tls12_ec))
    assert_match(/\AOK .*hello over ECDHE-ECDSA-AES(128|256)-GCM-SHA(256|384) \| TLS 1.2\z/, tls(:tls12_ec384))
    assert_match(/\AOK .*hello over ECDHE-RSA-.* \| TLS 1.2\z/, tls(:tls12_pkcs1))
    assert_match(/\AOK .*hello over ECDHE-RSA-.* \| TLS 1.2\z/, tls(:tls12_pss))
    assert_match(/\AOK .*\| TLS 1.2\z/, tls(:tls12, "api.facet.test"))
    # many connections: every key exchange and record path, both curves
    10.times { assert_match(/\| TLS 1.2\z/, tls(:tls12_p256)) }
  end

  # Without the extended master secret (RFC 7627): accepted, since the
  # client never resumes or renegotiates; refused when required.
  def test_tls_1_2_without_extended_master_secret
    assert_match(/\AOK .*\| TLS 1.2\z/, tls(:tls12_noems))
    assert_match(/\AERROR .*extended master secret/, tls(:tls12_noems, env: { "FACET_TLS12_REQUIRE_EMS" => "1" }))
    assert_match(/\AOK .*\| TLS 1.2\z/, tls(:tls12, env: { "FACET_TLS12_REQUIRE_EMS" => "1" }))
  end

  # TLS 1.3 servers without X25519 ask again (HelloRetryRequest) for P-256.
  def test_tls_1_3_with_p256_after_a_hello_retry_request
    assert_match(/\AOK HTTP\/1.1 200 OK \| hello over TLS_AES_.* \| TLS 1.3\z/, tls(:tls13_p256))
    assert_match(/\AOK .* \| TLS 1.3\z/, tls(:tls13_p256_ec))
  end

  def test_tls_1_2_checks_stay_strict
    assert_match(/\AERROR certificate verify failed: certificate expired/, tls(:tls12_expired))
    assert_match(/\AERROR certificate verify failed: certificate is for/, tls(:tls12, "a.b.facet.test"))
    # what Facet does not offer: CBC, RSA key exchange, finite-field DHE, TLS 1.1
    assert_match(/\AERROR .*handshake_failure.*TLS 1.2 with ECDHE and AES-GCM/, tls(:tls12_cbc))
    assert_match(/\AERROR .*handshake_failure/, tls(:tls12_rsakx))
    assert_match(/\AERROR .*handshake_failure/, tls(:tls12_ffdhe))
    assert_match(/\AERROR /, tls(:tls11))
    # a key exchange on a curve Facet does not compute (P-384)
    assert_match(/\AERROR the server chose a key exchange curve Facet did not offer/, tls(:tls12_p384kx))
    assert_match(/\AERROR the server asked for a key exchange Facet does not offer/, tls(:tls13_p384kx))
    # a man in the middle stripping TLS 1.3 from the ClientHello
    assert_match(/\AERROR .*downgrade/, mitm(:downgrade, :tls13))
    # a tampered ServerKeyExchange
    assert_match(/\AERROR the server's ServerKeyExchange signature does not verify/, mitm(:bad_ske, :tls12))
    # (the same proxy, passing records through untouched, lets a handshake complete)
    assert_match(/\AOK .*\| TLS 1.2\z/, mitm(:none, :tls12))
  end

  # P-256 against OpenSSL, on random keys both ways.
  def test_p256_matches_openssl
    5.times do
      a = OpenSSL::PKey::EC.generate("prime256v1")
      b = OpenSSL::PKey::EC.generate("prime256v1")
      out = client("p256", a.private_key.to_s(16).rjust(64, "0"), b.public_key.to_bn.to_s(16).rjust(130, "0"))
      assert_equal "OK #{a.public_key.to_bn.to_s(16).downcase.rjust(130, "0")} #{a.derive(b).unpack1("H*")}", out
    end
  end

  def test_http_client_over_https
    assert_match(/\AOK 200 hello over TLS_AES/, client("get", "https://localhost:#{PORTS[:chain]}/x"))
    assert_match(/\AOK 200 hello over ECDHE-RSA-AES256-GCM-SHA384/, client("get", "https://localhost:#{port(:tls12_aes256)}/x"))
    assert_match(/\AERROR TLS handshake with 127.0.0.1 failed: certificate verify failed: certificate expired/,
                 client("get", "https://127.0.0.1:#{PORTS[:expired]}/"))
  end

  def test_smtp_starttls
    SMTP_LOG.clear
    env = { "SMTP_HOST" => "localhost", "SMTP_PORT" => PORTS[:smtp].to_s, "SMTP_USER" => "u", "SMTP_PASSWORD" => "pw" }
    assert_equal "OK sent", client("smtp", env: env)
    got = Timeout.timeout(5) { SMTP_LOG.pop }
    assert got[:tls], "the session switched to TLS"
    assert_equal ["", "u", "pw"], got[:auth], "AUTH went over TLS"
    assert_includes got[:data], "Hello over TLS"
    # a server whose certificate does not verify gets no credentials and no message
    SMTP_LOG.clear
    out = client("smtp", env: env.merge("SMTP_PORT" => PORTS[:smtp_bad].to_s))
    assert_match(/\AERROR SMTP: TLS with localhost failed: certificate verify failed/, out)
    bad = Timeout.timeout(5) { SMTP_LOG.pop }
    assert_nil bad[:auth]
    assert_equal "", bad[:data]
  end

  def test_smtp_starttls_with_a_tls_1_2_server
    SMTP_LOG.clear
    env = { "SMTP_HOST" => "localhost", "SMTP_PORT" => PORTS[:smtp12].to_s, "SMTP_USER" => "u", "SMTP_PASSWORD" => "pw" }
    assert_equal "OK sent", client("smtp", env: env)
    got = Timeout.timeout(5) { SMTP_LOG.pop }
    assert got[:tls]
    assert_equal ["", "u", "pw"], got[:auth]
    assert_includes got[:data], "Hello over TLS"
  end

  # A man in the middle that strips STARTTLS from the EHLO reply used to
  # get AUTH PLAIN (the password) in clear under SMTP_TLS=auto.
  def test_smtp_refuses_credentials_without_tls
    SMTP_LOG.clear
    env = { "SMTP_HOST" => "localhost", "SMTP_PORT" => PORTS[:smtp_plain].to_s, "SMTP_USER" => "u", "SMTP_PASSWORD" => "pw" }
    assert_match(/\AERROR SMTP: localhost offered no STARTTLS; refusing to send credentials/, client("smtp", env: env))
    got = Timeout.timeout(5) { SMTP_LOG.pop }
    assert_nil got[:auth]
    assert_equal "", got[:data]
  end

  # Addresses and subjects with line breaks used to become extra SMTP
  # commands and header lines.
  def test_mail_header_injection_is_refused
    assert_match(/\AERROR mail: to contains a line break/, client("smtp_inject"))
    assert_match(/\AERROR mail: subject contains a line break/, client("subject_inject"))
  end

  def test_public_sites
    skip "set FACET_TLS_NETWORK=1 to try public HTTPS sites" unless ENV["FACET_TLS_NETWORK"] == "1"
    %w[example.com www.google.com github.com letsencrypt.org].each do |h|
      out = IO.popen([BIN, "tls", h, "443", h], err: [:child, :out], &:read).force_encoding(Encoding::UTF_8).scrub
      assert_match(/\AOK HTTP\/1.1 [23]\d\d /, out, h)
    end
  end
end
