# Files embedded in the binary are the bytes `rusp build` read when it
# started: a scratch app embeds a file (Rusp.embed_files) and serves a
# public/ file, both large enough to be assembled as blobs; once the build
# has written tmp/rusp/assets.rb (and long before the C compiler runs the
# assembler), the test rewrites both files with different, longer
# contents. The binary must serve the originals, whole.
#
#   ruby test/embed_snapshot_feature_test.rb
# Port: RUSP_TEST_PORT (default 10150..10179).
require "minitest/autorun"
require "net/http"
require "socket"
require "tmpdir"
require "timeout"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
system(File.join(ROOT, "cli/build.sh")) || abort("cannot build bin/rusp") unless File.exist?(RUSP)

TMP = Dir.mktmpdir("rusp-embed")
APP = File.join(TMP, "snapapp")
ORIGINAL_TXT = ("original embedded line\n" * 200).freeze
ORIGINAL_CSS = (".original { color: teal }\n" * 100).freeze

def write(rel, text)
  path = File.join(APP, rel)
  Dir.mkdir(File.dirname(path)) unless Dir.exist?(File.dirname(path))
  File.write(path, text)
end

Dir.mkdir(APP)
%w[config config/initializers app app/controllers data public].each { |d| Dir.mkdir(File.join(APP, d)) unless Dir.exist?(File.join(APP, d)) }
write("config/routes.rb", "Rusp.routes do\n  get \"/data\", to: \"pages#data\"\nend\n")
write("config/initializers/embeds.rb", "Rusp.embed_files \"data\", \"data/*.txt\"\n")
write("app/controllers/application_controller.rb", "class ApplicationController < Rusp::Controller\nend\n")
write("app/controllers/pages_controller.rb",
      "class PagesController < ApplicationController\n  def data\n    render plain: Rusp.embedded_file(\"data/big.txt\").to_s\n  end\nend\n")
write("data/big.txt", ORIGINAL_TXT)
write("public/big.css", ORIGINAL_CSS)

LOG = File.join(TMP, "build.log")
build = Process.spawn(RUSP, "build", chdir: APP, out: LOG, err: LOG)
# Between the two phases: tmp/rusp/assets.rb is written, the compile is still running.
assets = File.join(APP, "tmp/rusp/assets.rb")
changed = false
until changed
  if File.exist?(assets) && File.read(assets).include?("embed_blob")
    File.write(File.join(APP, "data/big.txt"), "CHANGED DURING THE BUILD\n" * 900)
    File.write(File.join(APP, "public/big.css"), ".changed { color: red }\n" * 900)
    changed = true
  elsif Process.wait(build, Process::WNOHANG)
    abort("rusp build ended before writing tmp/rusp/assets.rb:\n" + File.read(LOG))
  else
    sleep 0.05
  end
end
_, st = Process.wait2(build)
abort("rusp build failed:\n" + File.read(LOG)) unless st.success?

PORT = (ENV["RUSP_TEST_PORT"] || (10_150 + rand(30))).to_i
BIN = File.join(APP, "bin/snapapp")
SERVER = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "0", "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "e" * 64 },
                       [BIN, BIN], out: File.join(TMP, "server.log"), err: File.join(TMP, "server.log"), chdir: TMP)
Timeout.timeout(20) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue Errno::ECONNREFUSED
    sleep 0.05
    retry
  end
end
Minitest.after_run do
  Process.kill("TERM", SERVER) rescue nil
  Process.wait(SERVER) rescue nil
end

class EmbedSnapshotTest < Minitest::Test
  def get(path)
    Net::HTTP.start("127.0.0.1", PORT) { |h| h.get(path) }
  end

  def test_the_files_were_blobs_and_were_changed_mid_build
    code = File.read(File.join(APP, "tmp/rusp/assets.rb"))
    assert_includes code, "Rusp.embed_blob(\"data/big.txt\""
    assert_includes code, "Rusp.asset_blob(\"/big.css\""
    refute_equal ORIGINAL_TXT, File.read(File.join(APP, "data/big.txt"))
  end

  def test_the_embedded_file_is_the_snapshot
    r = get("/data")
    assert_equal "200", r.code
    assert_equal ORIGINAL_TXT, r.body.force_encoding("UTF-8")
  end

  def test_the_public_file_is_the_snapshot
    r = get("/big.css")
    assert_equal "200", r.code
    assert_equal ORIGINAL_CSS, r.body.force_encoding("UTF-8")
  end
end
