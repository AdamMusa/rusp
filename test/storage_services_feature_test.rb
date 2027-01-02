# Attachments through the storage services other than disk and S3, end to
# end in examples/files (which compiles them in with `also:`): one server
# per service on the same binary, RUSP_STORAGE_SERVICE choosing --
#
# * gcs: Google Cloud Storage against the fake Google services of the gcs
#   integration (token grant with an RS256 JWT, bearer tokens, V4 signed
#   URLs verified with the service account's public key);
# * azure: Azure Blob Storage against the azure integration's fake (Shared
#   Key and SAS checked);
# * mirror: primary disk, mirrors gcs and azure (the mirror
#   service): uploads land on all three, reads come from disk, a
#   direct upload to the disk is copied to the mirrors by the job runner,
#   purging deletes everywhere.
#
# For each: an upload attaches and lands in the service, the app's blob URL
# redirects to a signed URL the fake accepts (and refuses once changed),
# direct uploads PUT straight to the service with the headers the app
# gives, and destroying the record deletes the object.
#
#   ruby test/storage_services_feature_test.rb
# Ports: RUSP_TEST_PORT .. +5.
require "minitest/autorun"
require_relative "support/engine"
require "net/http"
require "json"
require "tmpdir"
require "timeout"
require "socket"
require "digest"
require "uri"
require_relative "../lib/rusp/integrations/gcs/test/fake_google"
require_relative "../lib/rusp/integrations/azure/test/fake_azure"

ROOT = File.expand_path("..", __dir__)
APP_DIR = File.join(ROOT, "examples/files")
BIN = File.join(APP_DIR, "bin/files")
srcs = Dir.glob(File.join(ROOT, "lib/**/*.rb")) + Dir.glob(File.join(APP_DIR, "{app,config,db}/**/*"))
if RuspTestEngine.compile? && (!File.exist?(BIN) || srcs.any? { |f| File.mtime(f) > File.mtime(BIN) })
  warn "building #{APP_DIR} ..."
  system(File.join(ROOT, "bin/rusp"), "build", chdir: APP_DIR, out: File::NULL) || abort("build failed")
end

BASE = (ENV["RUSP_TEST_PORT"] || 9620).to_i
GCS_PORT = BASE
AZURE_PORT = BASE + 2
APPS = { "gcs" => BASE + 3, "azure" => BASE + 4, "mirror" => BASE + 5 }
FakeGoogle.start(GCS_PORT, BASE + 1)
FakeAzure.start(AZURE_PORT)
DIR = Dir.mktmpdir("rusp-storage-services")
File.write(File.join(DIR, "sa.json"), FakeGoogle.key_json(GCS_PORT))

COMMON = {
  "RUSP_WORKERS" => "1", "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "s" * 64, "RUSP_BCRYPT_COST" => "4",
  "RUSP_HOSTS" => "127.0.0.1,localhost", "ADMIN_PASSWORD" => "s3cret", "RUSP_JOBS_EAGER" => "1",
  "GCS_BUCKET" => FakeGoogle::BUCKET, "GCS_ENDPOINT" => "http://127.0.0.1:#{GCS_PORT}", "GCS_PREFIX" => "files/",
  "GCS_CREDENTIALS" => File.join(DIR, "sa.json"),
  "AZURE_STORAGE_ACCOUNT" => FakeAzure::ACCOUNT, "AZURE_STORAGE_ACCESS_KEY" => FakeAzure::KEY_B64,
  "AZURE_STORAGE_CONTAINER" => FakeAzure::CONTAINER, "AZURE_STORAGE_ENDPOINT" => "http://127.0.0.1:#{AZURE_PORT}/#{FakeAzure::ACCOUNT}",
  "AZURE_STORAGE_PREFIX" => "files/", "RUSP_STORAGE_PRIMARY" => "disk", "RUSP_STORAGE_MIRRORS" => "gcs,azure"
}
PIDS = {}
APPS.each do |svc, port|
  d = File.join(DIR, svc)
  Dir.mkdir(d)
  log = File.join(d, "server.log")
  PIDS[svc] = Process.spawn(COMMON.merge("PORT" => port.to_s, "RUSP_STORAGE_SERVICE" => svc, "TMPDIR" => d,
                                         "DATABASE_PATH" => File.join(d, "app.sqlite3"), "RUSP_STORAGE_PATH" => File.join(d, "storage")),
                            *RuspTestEngine.command(APP_DIR, BIN), out: log, err: log, chdir: d)
end
APPS.each_value do |port|
  Timeout.timeout(RuspTestEngine.boot_timeout(20)) do
    TCPSocket.new("127.0.0.1", port).close
  rescue Errno::ECONNREFUSED
    sleep 0.05
    retry
  end
end
Minitest.after_run do
  PIDS.each_value { |pid| Process.kill("TERM", pid) rescue nil }
  PIDS.each_value { |pid| Process.wait(pid) rescue nil }
end

class StorageClient
  attr_reader :last

  def initialize(port)
    @port = port
    @cookies = {}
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

  def get(path)
    req(Net::HTTP::Get.new(path))
  end

  def token(path = "/users/new")
    get(path).body[/name="authenticity_token" value="([^"]+)"/, 1]
  end

  def csrf
    get("/users/new").body[/<meta name="csrf-token" content="([^"]+)"/, 1]
  end

  def signup(name, files)
    boundary = "----rusp#{rand(1 << 30)}"
    parts = [["authenticity_token", token], ["user[name]", name], ["user[email]", "#{name}@example.com"],
             ["user[password]", "pw-#{name}"]] + files
    body = +"".b
    parts.each do |n, v|
      body << "--#{boundary}\r\n".b
      if v.is_a?(Array)
        body << "Content-Disposition: form-data; name=\"#{n}\"; filename=\"#{v[0]}\"\r\nContent-Type: #{v[1]}\r\n\r\n".b << v[2].b
      else
        body << "Content-Disposition: form-data; name=\"#{n}\"\r\n\r\n#{v}".b
      end
      body << "\r\n".b
    end
    body << "--#{boundary}--\r\n".b
    r = Net::HTTP::Post.new("/users")
    r.body = body
    r["Content-Type"] = "multipart/form-data; boundary=#{boundary}"
    r["Accept"] = "application/json"
    req(r)
  end

  def form_post(path, form)
    r = Net::HTTP::Post.new(path)
    r.set_form_data(form)
    r["Accept"] = "application/json"
    req(r)
  end

  def direct_upload(bytes, filename, ctype)
    r = Net::HTTP::Post.new("/rusp/storage/direct_uploads")
    r["Content-Type"] = "application/json"
    r["Accept"] = "application/json"
    r["X-CSRF-Token"] = csrf.to_s
    r.body = JSON.generate(blob: { filename: filename, content_type: ctype, byte_size: bytes.bytesize, checksum: Digest::SHA256.hexdigest(bytes) })
    req(r)
  end
end

class StorageServicesFeatureTest < Minitest::Test
  def object(svc, key)
    case svc
    when "gcs" then FakeGoogle::OBJECTS["files/" + key]
    when "azure" then FakeAzure::OBJECTS["files/" + key]
    end
  end

  def put(url, headers, body)
    u = URI(url)
    Net::HTTP.start(u.host, u.port) { |h| h.send_request("PUT", u.request_uri, body, headers) }
  end

  def wait_for(timeout = 10)
    t = Time.now
    sleep 0.1 until yield || Time.now - t > timeout
    yield
  end

  # upload -> object in the service -> 302 to a signed URL -> purge
  def roundtrip(svc)
    c = StorageClient.new(APPS[svc])
    data = "contents for #{svc} #{rand(1 << 30)}"
    c.signup("#{svc}#{rand(99_999)}", [["user[avatar]", ["note.txt", "text/plain", data]]])
    assert_equal "201", c.last.code, c.last.body
    u = JSON.parse(c.last.body)
    key = Digest::SHA256.hexdigest(data)
    assert_equal data, object(svc, key), "#{svc}: uploaded under the prefix"
    r = StorageClient.new(APPS[svc]).get(u["avatar"])
    assert_equal "302", r.code, "#{svc}: the blob URL redirects to the service"
    loc = r["location"]
    got = Net::HTTP.get_response(URI(loc))
    assert_equal ["200", data], [got.code, got.body], "#{svc}: the signed URL is accepted: #{loc}"
    assert_match(/\Ainline; filename="note.txt"/, got["content-disposition"])
    assert_equal "text/plain", got["content-type"]
    changed = loc.include?("X-Goog") ? loc.sub("X-Goog-Expires=", "X-Goog-Expires=1") : loc.sub("sp=r", "sp=rw")
    assert_equal "403", Net::HTTP.get_response(URI(changed)).code, "#{svc}: a changed URL is refused"
    tok = c.token("/users/#{u["id"]}")
    c.form_post("/users/#{u["id"]}", "_method" => "delete", "authenticity_token" => tok)
    assert_equal "303", c.last.code
    assert_nil object(svc, key), "#{svc}: destroying the record deletes the object"
  end

  def test_gcs_service
    roundtrip("gcs")
  end

  def test_azure_service
    roundtrip("azure")
  end

  # A direct upload: a random key (neither service checks a SHA-256), a
  # signed create-only PUT, then the form with the signed id.
  def direct(svc)
    c = StorageClient.new(APPS[svc])
    bytes = "direct #{svc} #{rand(1 << 30)}" * 3
    r = c.direct_upload(bytes, "d.txt", "text/plain")
    assert_equal "201", r.code, r.body
    blob = JSON.parse(r.body)
    refute_equal Digest::SHA256.hexdigest(bytes), blob["key"], "#{svc}: not content-addressed"
    up = blob["direct_upload"]
    # (GCS signs the type; an Azure SAS cannot, and the app serves its own type anyway)
    assert_equal "403", put(up["url"], up["headers"].merge("Content-Type" => "text/html"), bytes).code, "the type is signed" if svc == "gcs"
    res = put(up["url"], up["headers"], bytes)
    assert_includes %w[200 201], res.code, "#{svc}: #{res.body}"
    assert_equal bytes, object(svc, blob["key"])
    assert_includes %w[409 412], put(up["url"], up["headers"], "other bytes").code, "#{svc}: create-only"
    c.form_post("/users", "authenticity_token" => c.token, "user[name]" => "d#{rand(99_999)}", "user[email]" => "d#{rand(99_999)}@example.com",
                          "user[password]" => "pw-d", "user[avatar]" => blob["signed_id"])
    assert_equal "201", c.last.code, c.last.body
    loc = StorageClient.new(APPS[svc]).get(JSON.parse(c.last.body)["avatar"])["location"]
    assert_equal bytes, Net::HTTP.get_response(URI(loc)).body
  end

  def test_gcs_direct_upload
    direct("gcs")
  end

  def test_azure_direct_upload
    direct("azure")
  end

  def test_mirror_writes_everywhere_and_reads_from_the_primary
    c = StorageClient.new(APPS["mirror"])
    data = "mirrored #{rand(1 << 30)}"
    c.signup("mirror#{rand(99_999)}", [["user[avatar]", ["m.txt", "text/plain", data]]])
    assert_equal "201", c.last.code, c.last.body
    u = JSON.parse(c.last.body)
    key = Digest::SHA256.hexdigest(data)
    on_disk = Dir.glob(File.join(DIR, "mirror/storage/**/#{key}"))
    assert_equal 1, on_disk.size, "on the primary (disk)"
    assert_equal data, object("gcs", key), "mirrored to GCS"
    assert_equal data, object("azure", key), "mirrored to Azure"
    r = StorageClient.new(APPS["mirror"]).get(u["avatar"])
    assert_equal ["200", data], [r.code, r.body], "served from the primary (the disk: no redirect)"
    # a direct upload goes to the primary; the job runner copies it
    bytes = "direct to the mirror #{rand(1 << 30)}"
    r = c.direct_upload(bytes, "dm.txt", "text/plain")
    assert_equal "201", r.code, r.body
    blob = JSON.parse(r.body)
    up = blob["direct_upload"]
    assert_equal "204", put("http://127.0.0.1:#{APPS["mirror"]}#{up["url"]}", up["headers"], bytes).code
    assert wait_for { object("gcs", blob["key"]) == bytes && object("azure", blob["key"]) == bytes }, "copied to the mirrors by the job runner"
    tok = c.token("/users/#{u["id"]}")
    c.form_post("/users/#{u["id"]}", "_method" => "delete", "authenticity_token" => tok)
    assert_equal "303", c.last.code
    assert_nil object("gcs", key)
    assert_nil object("azure", key)
    assert_empty Dir.glob(File.join(DIR, "mirror/storage/**/#{key}"))
  end
end
