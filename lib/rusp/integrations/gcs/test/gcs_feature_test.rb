# The GCS integration against fake Google services (fake_google.rb) that
# verify what a real one would: the RS256 JWT of the token grant, bearer
# tokens, V4 signed URLs (GOOG4-RSA-SHA256, rebuilt and checked with the
# service account's public key), the metadata server's header and the IAM
# signBlob call. Rusp's side is a Spinel-compiled program (client.rb).
#
#   ruby lib/rusp/integrations/gcs/test/gcs_feature_test.rb
#   RUSP_TEST_PORT=9610 (two ports: the API and the metadata server)
require "minitest/autorun"
require "net/http"
require "tmpdir"
require_relative "fake_google"

ROOT = File.expand_path("../../../../..", __dir__)
SPINEL = ENV["SPINEL"] || File.join(Dir.home, "spinel-src-dl/spinel/spinel")
BASE = (ENV["RUSP_TEST_PORT"] || 9610).to_i
DIR = Dir.mktmpdir("rusp-gcs")
BIN = File.join(ROOT, "build/gcs_client")
FakeGoogle.start(BASE, BASE + 1)
KEYFILE = File.join(DIR, "sa.json")
File.write(KEYFILE, FakeGoogle.key_json(BASE))

Dir.mkdir(File.join(ROOT, "build")) unless Dir.exist?(File.join(ROOT, "build"))
log = File.join(DIR, "compile.log")
SQLITE = File.join(ROOT, "build/sqlite/librusp_sqlite3.a") # (Rusp::Storage loads the record layer)
system("sh", File.join(ROOT, "vendor/sqlite/build.sh"), out: File::NULL) unless File.exist?(SQLITE)
unless system(SPINEL, File.join(__dir__, "client.rb"), "-o", BIN, "--link", SQLITE, out: log, err: log)
  abort "gcs_feature_test: compiling client.rb failed:\n" + File.read(log).lines.reject { |l| l.include?("warning") }.last(30).join
end

class GCSFeatureTest < Minitest::Test
  ENVS = { "GCS_BUCKET" => FakeGoogle::BUCKET, "GCS_ENDPOINT" => "http://127.0.0.1:#{BASE}", "GCS_PREFIX" => "app/",
           "GCS_CREDENTIALS" => nil, "GOOGLE_APPLICATION_CREDENTIALS" => nil, "GCS_CREDENTIALS_JSON" => nil,
           "GCE_METADATA_HOST" => "127.0.0.1:#{BASE + 1}", "GCS_IAM_ENDPOINT" => "http://127.0.0.1:#{BASE}" }

  def run_client(*args, env: {})
    out = IO.popen(ENVS.merge(env), [BIN, *args], err: [:child, :out], &:read)
    out.lines.map(&:chomp).to_h { |l| l.split("=", 2) }.tap { |h| h["_raw"] = out }
  end

  def drain
    out = []
    out << FakeGoogle::LOG.pop until FakeGoogle::LOG.empty?
    out
  end

  def test_roundtrip_with_a_service_account_key_file
    drain
    r = run_client("roundtrip", env: { "GCS_CREDENTIALS" => KEYFILE })
    assert_equal "hello from rusp", r["get"], r["_raw"]
    assert_equal "true", r["head"]
    assert_equal "000162696e617279ff", r["svc"]
    assert_equal "nil", r["missing"]
    assert_equal "false", r["head_after_delete"]
    assert_equal "true", r["delete_missing"]
    assert FakeGoogle::OBJECTS.key?("app/blob-1")
    refute FakeGoogle::OBJECTS.key?("app/dir/hello world.txt")
    log = drain
    tokens = log.select { |l| l[0] == :token }
    assert_equal 1, tokens.size, "one token for the whole run: #{log.inspect}"
    assert tokens.all? { |l| l[2] }, "the JWT verified"
    assert log.select { |l| l[0] == :api }.all? { |l| l[2] }, "every request carried a valid bearer token"
  end

  def test_google_application_credentials_and_inline_json
    r = run_client("roundtrip", env: { "GOOGLE_APPLICATION_CREDENTIALS" => KEYFILE })
    assert_equal "hello from rusp", r["get"], r["_raw"]
    r = run_client("roundtrip", env: { "GCS_CREDENTIALS_JSON" => File.read(KEYFILE) })
    assert_equal "hello from rusp", r["get"], r["_raw"]
  end

  def test_tokens_are_cached_and_refreshed_before_they_expire
    FakeGoogle.token_life = 62 # valid for 2 s once the minute of margin is taken off
    before = FakeGoogle.token_count
    r = run_client("tokens", "3", env: { "GCS_CREDENTIALS" => KEYFILE })
    assert_equal "true", r["cached"], r["_raw"]
    assert_equal "true", r["refreshed"]
    assert_equal before + 2, FakeGoogle.token_count
  ensure
    FakeGoogle.token_life = 3600
  end

  def test_signed_get_urls
    FakeGoogle::OBJECTS["app/docs/report 1.txt"] = "report body"
    r = run_client("url", "docs/report 1.txt", env: { "GCS_CREDENTIALS" => KEYFILE })
    url = r["url"].to_s
    assert url.start_with?("http://127.0.0.1:#{BASE}/#{FakeGoogle::BUCKET}/app/docs/report%201.txt?"), r["_raw"]
    assert_includes url, "X-Goog-Algorithm=GOOG4-RSA-SHA256"
    assert_equal "true", r["same"], "the same URL within the minute (cached)"
    res = Net::HTTP.get_response(URI(url))
    assert_equal "200", res.code, res.body
    assert_equal "report body", res.body
    assert_equal "text/plain", res["content-type"]
    assert_equal "attachment; filename=\"x y.txt\"", res["content-disposition"]
    # anything changed breaks the signature
    [url.sub("response-content-type=text%2Fplain", "response-content-type=text%2Fhtml"),
     url.sub(/X-Goog-Signature=(.)/) { "X-Goog-Signature=" + ($1 == "0" ? "1" : "0") },
     url.sub("X-Goog-Expires=", "X-Goog-Expires=9"),
     url.sub("report%201.txt", "report%202.txt")].each do |bad|
      assert_equal "403", Net::HTTP.get_response(URI(bad)).code, bad
    end
    short = URI(r["short"].to_s)
    assert_match(/X-Goog-Expires=(60|120)&/, short.query, "a lifetime rounded up to the minute")
  end

  def test_direct_upload_put_url
    r = run_client("puturl", "du-upload-1", "image/png", env: { "GCS_CREDENTIALS" => KEYFILE })
    uri = URI(r["url"].to_s)
    headers = r["_raw"].lines.grep(/\Aheader=/).to_h { |l| l.chomp.delete_prefix("header=").split(": ", 2) }
    assert_equal({ "Content-Type" => "image/png", "x-goog-if-generation-match" => "0" }, headers)
    put = ->(h, body) { Net::HTTP.start(uri.host, uri.port) { |http| http.send_request("PUT", uri.request_uri, body, h) } }
    assert_equal "403", put.(headers.merge("Content-Type" => "text/html"), "<script>").code, "another type breaks the signature"
    assert_equal "403", put.({ "Content-Type" => "image/png" }, "x").code, "the precondition header is signed"
    assert_equal "200", put.(headers, "PNGDATA").code
    assert_equal "PNGDATA", FakeGoogle::OBJECTS["app/du-upload-1"]
    assert_equal "412", put.(headers, "OTHER").code, "create-only: the URL cannot replace the object"
    assert_equal "PNGDATA", FakeGoogle::OBJECTS["app/du-upload-1"]
  end

  # The declared size is signed (x-goog-content-length-range "n,n"): a
  # larger body is refused, and the header cannot be dropped.
  def test_direct_upload_put_url_binds_the_length
    r = run_client("puturl", "du-upload-2", "image/png", "7", env: { "GCS_CREDENTIALS" => KEYFILE })
    uri = URI(r["url"].to_s)
    headers = r["_raw"].lines.grep(/\Aheader=/).to_h { |l| l.chomp.delete_prefix("header=").split(": ", 2) }
    assert_equal "7,7", headers["x-goog-content-length-range"]
    put = ->(h, body) { Net::HTTP.start(uri.host, uri.port) { |http| http.send_request("PUT", uri.request_uri, body, h) } }
    assert_equal "403", put.(headers.reject { |k, _| k == "x-goog-content-length-range" }, "PNGDATA").code, "the range header is signed"
    assert_equal "400", put.(headers, "PNGDATA" * 1000).code, "a larger body than declared"
    assert_equal "200", put.(headers, "PNGDATA").code
  end

  def test_metadata_server_and_iam_sign_blob
    drain
    r = run_client("roundtrip")
    assert_equal "hello from rusp", r["get"], r["_raw"]
    log = drain
    assert log.any? { |l| l[0] == :metadata && l[1].end_with?("/token") }, log.inspect
    r = run_client("sign")
    assert_equal FakeGoogle::EMAIL, r["email"], r["_raw"]
    assert FakeGoogle::KEY.public_key.verify("SHA256", [r["sig"]].pack("H*"), "rusp")
    assert drain.any? { |l| l[0] == :sign_blob && l[2] }
    FakeGoogle::OBJECTS["app/meta.txt"] = "via signBlob"
    r = run_client("url", "meta.txt")
    res = Net::HTTP.get_response(URI(r["url"].to_s))
    assert_equal ["200", "via signBlob"], [res.code, res.body]
  end

  def test_bad_credentials_fail_clearly_without_leaking_the_key
    r = run_client("roundtrip", env: { "GCS_CREDENTIALS_JSON" => "{\"type\":\"authorized_user\",\"refresh_token\":\"secret-rt\"}" })
    assert_match(/error=Rusp::GoogleAuth::Error: .*service_account/, r["_raw"])
    refute_includes r["_raw"], "secret-rt"
    r = run_client("roundtrip", env: { "GCS_CREDENTIALS_JSON" => "{not json" })
    assert_match(/error=.*not JSON/, r["_raw"])
    other = JSON.parse(FakeGoogle.key_json(BASE)).merge("private_key" => OpenSSL::PKey::RSA.new(2048).private_to_pem)
    r = run_client("roundtrip", env: { "GCS_CREDENTIALS_JSON" => JSON.generate(other) })
    assert_match(/error=.*token request: HTTP 400/, r["_raw"], "a key Google does not know is refused")
    refute_includes r["_raw"], "PRIVATE KEY"
    r = run_client("roundtrip", env: { "GCS_CREDENTIALS" => File.join(DIR, "missing.json") })
    assert_match(/error=.*does not exist/, r["_raw"])
  end
end
