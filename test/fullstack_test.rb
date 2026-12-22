# End-to-end test of a generated, scaffolded Facet app (examples/notes):
# HTML forms with sessions/CSRF/flash, the ORM on SQLite shared by every
# worker process, background jobs in their own supervised process,
# mailers, the JSON API, embedded assets.
#
#   ruby test/fullstack_test.rb examples/notes/bin/notes
require "minitest/autorun"
require "net/http"
require "json"
require "tmpdir"
require "timeout"
require "socket"
require "base64"

BIN = File.expand_path(ARGV.shift || "examples/notes/bin/notes")
PORT = (ENV["FACET_TEST_PORT"] || (7600 + rand(300))).to_i
DIR = Dir.mktmpdir("facet-notes")
LOG = File.join(DIR, "server.log")
MASTER = Process.spawn({ "PORT" => PORT.to_s, "FACET_WORKERS" => "4", "DATABASE_PATH" => File.join(DIR, "test.sqlite3"),
                         "FACET_MAIL_DELIVERY" => "log", "FACET_ENV" => "production", "SECRET_KEY_BASE" => "x" * 64 },
                       [BIN, BIN], out: LOG, err: LOG, chdir: DIR)
Timeout.timeout(10) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue Errno::ECONNREFUSED
    sleep 0.05
    retry
  end
end
Minitest.after_run do
  Process.kill("TERM", MASTER) rescue nil
  Process.wait(MASTER) rescue nil
end

# A tiny browser: keeps cookies, follows nothing automatically.
class Browser
  attr_reader :last

  def initialize
    @cookies = {}
  end

  def get(path)
    req(Net::HTTP::Get.new(path))
  end

  def post(path, form)
    r = Net::HTTP::Post.new(path)
    r.set_form_data(form)
    req(r)
  end

  def req(r)
    r["Cookie"] = @cookies.map { |k, v| "#{k}=#{v}" }.join("; ") unless @cookies.empty?
    res = Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(r) }
    (res.get_fields("set-cookie") || []).each do |c|
      k, v = c.split(";").first.split("=", 2)
      v.to_s.empty? ? @cookies.delete(k) : @cookies[k] = v
    end
    @last = res
  end

  def token(html)
    html[/name="authenticity_token" value="([^"]+)"/, 1]
  end
end

class FullStackTest < Minitest::Test
  def create_note(b, title, body = "body")
    t = b.token(b.get("/notes/new").body)
    b.post("/notes", "authenticity_token" => t, "note[title]" => title, "note[body]" => body, "note[pinned]" => "1")
  end

  def test_home_and_layout
    r = Net::HTTP.get_response("127.0.0.1", "/", PORT)
    assert_equal "200", r.code
    assert_match "<h1>Welcome to Notes</h1>", r.body
    assert_match 'name="csrf-token"', r.body
  end

  def test_embedded_asset_with_etag
    r = Net::HTTP.get_response("127.0.0.1", "/app.css", PORT)
    assert_equal "200", r.code
    assert_match "text/css", r["content-type"]
    req = Net::HTTP::Get.new("/app.css")
    req["If-None-Match"] = r["etag"]
    assert_equal "304", Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(req) }.code
  end

  def test_scaffold_crud_with_flash
    b = Browser.new
    r = create_note(b, "Shopping list")
    assert_equal "302", r.code
    path = URI(r["location"]).path
    page = b.get(path).body
    assert_match "Note was successfully created.", page
    assert_match "Shopping list", page
    refute_match "successfully created", b.get(path).body, "flash shows once"
    t = b.token(b.get(path + "/edit").body)
    assert_equal "303", b.post(path, "authenticity_token" => t, "_method" => "patch", "note[title]" => "Groceries").code
    assert_match "Groceries", b.get(path).body
    assert_equal "303", b.post(path, "authenticity_token" => t, "_method" => "delete").code
    assert_equal "404", b.get(path).code
  end

  def test_validation_rerenders_form_422
    b = Browser.new
    r = create_note(b, "")
    assert_equal "422", r.code
    assert_match "Title can&#39;t be blank", r.body
  end

  def test_csrf_rejects_forged_post
    b = Browser.new
    b.get("/notes/new")
    assert_equal "422", b.post("/notes", "note[title]" => "forged").code
    assert_equal "422", b.post("/notes", "authenticity_token" => "wrong", "note[title]" => "forged").code
  end

  def test_tampered_session_cookie_is_ignored
    b = Browser.new
    b.get("/notes/new")
    req = Net::HTTP::Post.new("/notes")
    req.set_form_data("authenticity_token" => "abc", "note[title]" => "x")
    forged = Base64.urlsafe_encode64(JSON.generate("_csrf_token" => "abc"), padding: false) rescue nil
    req["Cookie"] = "_facet_session=#{forged}--deadbeef"
    assert_equal "422", Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(req) }.code
  end

  def test_records_are_shared_by_all_worker_processes
    b = Browser.new
    create_note(b, "Shared #{rand(1_000_000)}")
    id = URI(b.last["location"]).path.split("/").last
    # 40 fresh connections land on the 4 workers in turn: all see the row.
    40.times { assert_equal "200", Net::HTTP.get_response("127.0.0.1", "/api/notes/#{id}", PORT).code }
  end

  def test_background_job_runs_in_its_own_process
    b = Browser.new
    create_note(b, "Job target", "original")
    id = URI(b.last["location"]).path.split("/").last
    body = nil
    Timeout.timeout(10) do
      loop do
        body = JSON.parse(Net::HTTP.get("127.0.0.1", "/api/notes/#{id}", PORT))["body"]
        break if body.include?("[processed by job]")
        sleep 0.1
      end
    end
    assert_equal "original [processed by job]", body
  end

  def test_mail_is_delivered_through_the_queue
    b = Browser.new
    create_note(b, "Mail me #{rand(1000)}")
    Timeout.timeout(10) { sleep 0.1 until File.read(LOG).include?("subject=\"New note: Mail me") }
    assert_match "to=owner@example.com", File.read(LOG)
  end

  def test_json_api
    b = Browser.new
    create_note(b, "API note")
    list = JSON.parse(Net::HTTP.get("127.0.0.1", "/api/notes", PORT))
    assert list.any? { |n| n["title"] == "API note" && n["pinned"] == true }
    r = Net::HTTP.get_response("127.0.0.1", "/api/notes/999999", PORT)
    assert_equal "404", r.code
    assert_match "Couldn't find Note", JSON.parse(r.body)["error"]
  end

  def test_zz_job_runner_restarts_after_kill
    runner = File.read(LOG)[/job runner booted \(pid (\d+)\)/, 1].to_i
    assert runner > 0
    Process.kill("KILL", runner)
    Timeout.timeout(10) { sleep 0.1 until File.read(LOG).scan(/job runner booted/).size >= 2 }
    b = Browser.new
    create_note(b, "After restart", "x")
    id = URI(b.last["location"]).path.split("/").last
    Timeout.timeout(10) do
      sleep 0.1 until JSON.parse(Net::HTTP.get("127.0.0.1", "/api/notes/#{id}", PORT))["body"].include?("processed")
    end
  end
end
