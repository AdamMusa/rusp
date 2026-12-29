# Scripted LSP client for the alpha5 QA: ruby lsp_client.rb APP_DIR
# Starts `rusp lsp` in APP_DIR, opens posts_controller.rb, changes it to have
# deliberate errors, and checks diagnostics, a quick fix, completion, hover
# and definition (each timed).
require "json"
require "open3"
require "timeout"

app = File.expand_path(ARGV[0] || ".")
Dir.chdir(app)
$fails = []
def ok(name, cond, detail = "")
  puts "#{cond ? 'PASS' : 'FAIL'} #{name}#{detail.empty? ? '' : ' -- ' + detail}"
  $fails << name unless cond
end

routes = File.read("config/routes.rb")
File.write("config/routes.rb", routes.sub(/^(\s*)resources :posts\n/) { "#{$1}resources :posts\n#{$1}get \"/qa_missing\", to: \"posts#qa_missing\"\n" })
at_exit { File.write(File.join(app, "config/routes.rb"), routes) }
stdin, stdout, stderr, wait = Open3.popen3("rusp", "lsp")
Thread.new { stderr.each_line { |l| (File.open(File.join(app, "lsp-stderr.log"), "a") { |f| f.write(l) }) } }
$id = 0
$inbox = Queue.new
Thread.new do
  loop do
    len = nil
    while (line = stdout.gets)
      line = line.strip
      break if line.empty?
      len = line.split(":", 2)[1].to_i if line.downcase.start_with?("content-length")
    end
    break unless len
    $inbox << JSON.parse(stdout.read(len))
  end
end
$pending = []
def send_msg(h)
  b = JSON.generate(h.merge("jsonrpc" => "2.0"))
  $stdin_io.write("Content-Length: #{b.bytesize}\r\n\r\n#{b}")
  $stdin_io.flush
end
$stdin_io = stdin
def request(method, params, timeout = 60)
  $id += 1
  id = $id
  t = Time.now
  send_msg("id" => id, "method" => method, "params" => params)
  Timeout.timeout(timeout) do
    loop do
      m = $inbox.pop
      if m["id"] == id && !m.key?("method")
        return [m, Time.now - t]
      elsif m["method"] && m.key?("id")
        send_msg("id" => m["id"], "result" => nil) # server -> client request
      else
        $pending << m
      end
    end
  end
end
def notify(method, params) = send_msg("method" => method, "params" => params)
def wait_diags(uri, after_version, timeout = 30)
  Timeout.timeout(timeout) do
    loop do
      found = $pending.reverse.find { |m| m["method"] == "textDocument/publishDiagnostics" && m["params"]["uri"] == uri && (m["params"]["version"].nil? || m["params"]["version"] >= after_version) }
      if found
        $pending.delete(found)
        return found["params"]["diagnostics"]
      end
      m = $inbox.pop
      if m["method"] && m.key?("id")
        send_msg("id" => m["id"], "result" => nil)
      else
        $pending << m
      end
    end
  end
end

uri = "file://#{app}/app/controllers/posts_controller.rb"
orig = File.read("app/controllers/posts_controller.rb")
t0 = Time.now
init, dt = request("initialize", { "processId" => Process.pid, "rootUri" => "file://#{app}", "capabilities" => { "textDocument" => { "publishDiagnostics" => { "tagSupport" => { "valueSet" => [1, 2] } }, "codeAction" => { "codeActionLiteralSupport" => { "codeActionKind" => { "valueSet" => ["quickfix"] } } } } } }, 120)
ok("initialize", init["result"] && init["result"]["capabilities"], format("%.2fs", dt))
notify("initialized", {})
notify("textDocument/didOpen", { "textDocument" => { "uri" => uri, "languageId" => "ruby", "version" => 1, "text" => orig } })
d1 = wait_diags(uri, 1, 5) rescue nil
ok("didOpen: no diagnostics on the clean scaffold controller", d1.nil? || d1.empty?, d1 ? d1.map { |d| d["message"] }.join(" | ") : "(none published)")

bad = orig.sub("class PostsController < ApplicationController\n", "class PostsController < ApplicationController\n  before_filter :set_post_qa\n\n  def qa_missing\n    @x = Post.ne\n  end\n")
lines = bad.lines
nl = lines.index { |l| l.include?("Post.ne\n") }
tc = Time.now
notify("textDocument/didChange", { "textDocument" => { "uri" => uri, "version" => 2 }, "contentChanges" => [{ "text" => bad }] })
d2 = (wait_diags(uri, 2, 60) rescue nil) || []
dd = Time.now - tc
ok("diagnostics after a change < 0.5s", dd < 0.5 && !d2.empty?, format("%.3fs", dd))
puts "diagnostics after didChange:"
d2.each { |d| puts "  line #{d['range']['start']['line'] + 1} sev=#{d['severity']} tags=#{d['tags'].inspect} code=#{d['code']}: #{d['message']}" }
ne = d2.find { |d| d["message"] =~ /\bne\b/ }
ok("Post.ne is an error (red) with 'did you mean new'", ne && ne["severity"] == 1 && ne["message"].include?("new"), ne.to_s)
mv = d2.find { |d| d["message"] =~ /view|template/i && d["message"] =~ /qa_missing/ }
ok("missing view is a warning (yellow)", mv && mv["severity"] == 2, mv.to_s)
bf = d2.find { |d| d["message"] =~ /before_filter/ }
ok("before_filter is struck through (tag 2 = Deprecated)", bf && (bf["tags"] || []).include?(2), bf.to_s)
if mv
  ca, dt = request("textDocument/codeAction", { "textDocument" => { "uri" => uri }, "range" => mv["range"], "context" => { "diagnostics" => [mv] } })
  acts = ca["result"] || []
  create = acts.find { |a| a["title"].to_s =~ /create/i }
  ok("missing view has a 'Create' quick fix", create, acts.map { |a| a["title"] }.join(" | ") + format(" (%.3fs)", dt))
end
if ne
  ca, dt = request("textDocument/codeAction", { "textDocument" => { "uri" => uri }, "range" => ne["range"], "context" => { "diagnostics" => [ne] } })
  puts "  Post.ne quick fixes: " + (ca["result"] || []).map { |a| a["title"] }.join(" | ")
end
col = lines[nl].index("Post.ne") + 5
comp, dt = request("textDocument/completion", { "textDocument" => { "uri" => uri }, "position" => { "line" => nl, "character" => col } })
items = comp["result"].is_a?(Hash) ? comp["result"]["items"] : (comp["result"] || [])
ok("completion after 'Post.' < 0.5s, includes new/where", dt < 0.5 && items.any? { |i| i["label"].to_s.start_with?("new") } && items.any? { |i| i["label"].to_s.start_with?("where") }, format("%.3fs, %d items: %s", dt, items.size, items.first(8).map { |i| i["label"] }.join(",")))
pc = lines[nl].index("Post") + 1
hov, dt = request("textDocument/hover", { "textDocument" => { "uri" => uri }, "position" => { "line" => nl, "character" => pc } })
hv = hov["result"] && hov["result"]["contents"]
ok("hover on Post < 0.5s", dt < 0.5 && hv, format("%.3fs: %s", dt, hv.to_s[0, 160].gsub("\n", " ")))
dfn, dt = request("textDocument/definition", { "textDocument" => { "uri" => uri }, "position" => { "line" => nl, "character" => pc } })
r = dfn["result"]; r = r.first if r.is_a?(Array)
ok("definition of Post -> app/models/post.rb < 0.5s", dt < 0.5 && r && (r["uri"] || r["targetUri"]).to_s.end_with?("app/models/post.rb"), format("%.3fs: %s", dt, r.to_s[0, 160]))
request("shutdown", nil) rescue nil
notify("exit", nil)
wait.join rescue nil
puts "LSP total #{format('%.1fs', Time.now - t0)}; #{$fails.empty? ? 'ALL PASS' : 'FAILED: ' + $fails.join('; ')}"
exit($fails.empty? ? 0 : 1)
