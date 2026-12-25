# The Azure integration against a fake Blob service (fake_azure.rb) that
# rebuilds and checks every Shared Key signature and SAS token. Facet's
# side is a Spinel-compiled program (client.rb).
#
#   ruby lib/facet/integrations/azure/test/azure_feature_test.rb
#   FACET_TEST_PORT=9612 (one port)
require "minitest/autorun"
require "net/http"
require "tmpdir"
require_relative "fake_azure"

ROOT = File.expand_path("../../../../..", __dir__)
SPINEL = ENV["SPINEL"] || File.join(Dir.home, "spinel-src-dl/spinel/spinel")
BASE = (ENV["FACET_TEST_PORT"] || 9612).to_i
DIR = Dir.mktmpdir("facet-azure")
BIN = File.join(ROOT, "build/azure_client")
FakeAzure.start(BASE)

Dir.mkdir(File.join(ROOT, "build")) unless Dir.exist?(File.join(ROOT, "build"))
log = File.join(DIR, "compile.log")
SQLITE = File.join(ROOT, "build/sqlite/libfacet_sqlite3.a") # (Facet::Storage loads the record layer)
system("sh", File.join(ROOT, "vendor/sqlite/build.sh"), out: File::NULL) unless File.exist?(SQLITE)
unless system(SPINEL, File.join(__dir__, "client.rb"), "-o", BIN, "--link", SQLITE, out: log, err: log)
  abort "azure_feature_test: compiling client.rb failed:\n" + File.read(log).lines.reject { |l| l.include?("warning") }.last(30).join
end

class AzureFeatureTest < Minitest::Test
  ENDPOINT = "http://127.0.0.1:#{BASE}/#{FakeAzure::ACCOUNT}"
  ENVS = { "AZURE_STORAGE_ACCOUNT" => FakeAzure::ACCOUNT, "AZURE_STORAGE_ACCESS_KEY" => FakeAzure::KEY_B64,
           "AZURE_STORAGE_CONTAINER" => FakeAzure::CONTAINER, "AZURE_STORAGE_ENDPOINT" => ENDPOINT,
           "AZURE_STORAGE_PREFIX" => "app/", "AZURE_STORAGE_CONNECTION_STRING" => nil }

  def run_client(*args, env: {})
    out = IO.popen(ENVS.merge(env), [BIN, *args], err: [:child, :out], &:read)
    out.lines.map(&:chomp).to_h { |l| l.split("=", 2) }.tap { |h| h["_raw"] = out }
  end

  def drain
    out = []
    out << FakeAzure::LOG.pop until FakeAzure::LOG.empty?
    out
  end

  def test_shared_key_roundtrip
    drain
    r = run_client("roundtrip")
    assert_equal "hello from facet", r["get"], r["_raw"]
    assert_equal "true", r["head"]
    assert_equal "000162696e617279ff", r["svc"]
    assert_equal "0", r["empty"], "a zero-length blob (empty Content-Length in the string to sign)"
    assert_equal "nil", r["missing"]
    assert_equal "false", r["head_after_delete"]
    assert_equal "true", r["delete_missing"]
    assert_equal "text/plain", FakeAzure::TYPES["app/dir/hello world.txt"]
    log = drain
    refute_empty log
    assert log.all? { |l| l[0] == :shared_key && l[2] }, log.inspect
  end

  def test_connection_string
    cs = "DefaultEndpointsProtocol=http;AccountName=#{FakeAzure::ACCOUNT};AccountKey=#{FakeAzure::KEY_B64};BlobEndpoint=#{ENDPOINT};"
    r = run_client("roundtrip", env: { "AZURE_STORAGE_ACCOUNT" => nil, "AZURE_STORAGE_ACCESS_KEY" => nil,
                                       "AZURE_STORAGE_ENDPOINT" => nil, "AZURE_STORAGE_CONNECTION_STRING" => cs })
    assert_equal "hello from facet", r["get"], r["_raw"]
  end

  def test_a_wrong_key_is_refused
    r = run_client("roundtrip", env: { "AZURE_STORAGE_ACCESS_KEY" => Base64.strict_encode64(Random.bytes(64)) })
    assert_match(/error=Facet::Azure::Error: Azure PUT dir\/hello world.txt: HTTP 403/, r["_raw"])
    refute_includes r["_raw"], FakeAzure::KEY_B64
  end

  def test_sas_download_urls
    FakeAzure::OBJECTS["app/docs/report 1.txt"] = "report body"
    r = run_client("url", "docs/report 1.txt")
    url = r["url"].to_s
    assert url.start_with?("#{ENDPOINT}/#{FakeAzure::CONTAINER}/app/docs/report%201.txt?sv="), r["_raw"]
    res = Net::HTTP.get_response(URI(url))
    assert_equal "200", res.code, res.body
    assert_equal "report body", res.body
    assert_equal "text/plain", res["content-type"]
    assert_equal "attachment; filename=\"x y.txt\"", res["content-disposition"]
    [url.sub("rsct=text%2Fplain", "rsct=text%2Fhtml"), url.sub("sp=r", "sp=rwd"), url.sub("report%201", "report%202")].each do |bad|
      assert_equal "403", Net::HTTP.get_response(URI(bad)).code, bad
    end
    put = Net::HTTP.start("127.0.0.1", BASE) { |h| h.send_request("PUT", URI(url).request_uri, "x", "x-ms-blob-type" => "BlockBlob") }
    assert_equal "403", put.code, "a read SAS cannot write"
    assert_equal "403", Net::HTTP.get_response(URI(r["expired"].to_s)).code, "an expired SAS"
  end

  def test_direct_upload_sas
    r = run_client("puturl", "du-upload-1", "image/png")
    uri = URI(r["url"].to_s)
    assert_includes uri.query, "sp=c&"
    headers = r["_raw"].lines.grep(/\Aheader=/).to_h { |l| l.chomp.delete_prefix("header=").split(": ", 2) }
    assert_equal({ "Content-Type" => "image/png", "x-ms-blob-type" => "BlockBlob" }, headers)
    put = ->(body) { Net::HTTP.start(uri.host, uri.port) { |http| http.send_request("PUT", uri.request_uri, body, headers) } }
    assert_equal "201", put.("PNGDATA").code
    assert_equal ["PNGDATA", "image/png"], [FakeAzure::OBJECTS["app/du-upload-1"], FakeAzure::TYPES["app/du-upload-1"]]
    assert_equal "409", put.("OTHER").code, "create-only: the SAS cannot replace the blob"
    get = Net::HTTP.get_response(URI(uri.to_s))
    assert_equal "403", get.code, "a create SAS cannot read"
  end
end
