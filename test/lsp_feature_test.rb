# The Rusp language server (`rusp lsp`, gem rusp_lsp), driven over stdio as
# an editor drives it, on a copy of test/fixtures/lsp_app: initialize,
# didOpen of files with each kind of mistake (the diagnostics and their
# ranges, and the quick fixes), live re-checks on didChange, completion at
# given positions, go to definition, hover and document symbols; Spinel's
# own analysis on save; the time the checks take on a Campfire-sized app;
# the time from a keystroke to its diagnostics, from a completion request
# to its answer and from a first open to its diagnostics, there; and no
# false positives over every example app.
#
#   ruby test/lsp_feature_test.rb
#   RUSP_LSP_TEST_SPINEL=0 ruby test/lsp_feature_test.rb   # without the test that runs the real Spinel
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "json"
require "timeout"
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = Dir.mktmpdir("rusp-lsp")
APP = File.join(WORK, "lsp_app")
FileUtils.cp_r(File.join(ROOT, "test/fixtures/lsp_app"), APP)
Minitest.after_run { FileUtils.rm_rf(WORK) }

# The server binary is compiled once (Spinel); later runs reuse it.
# RUSP_LSP_TEST_CMD runs another command instead (the sources on an interpreter).
LSP = ENV["RUSP_LSP_TEST_CMD"] ? ENV["RUSP_LSP_TEST_CMD"].split(" ") : [RUSP, "lsp"]
unless ENV["RUSP_LSP_TEST_CMD"]
  build_out, build_st = Open3.capture2e(RUSP, "lsp", "--build")
  raise "rusp lsp --build failed:\n#{build_out}" unless build_st.success?
end

# A minimal LSP client: framed JSON-RPC over the server's stdin/stdout.
class LspClient
  attr_reader :diagnostics, :versions, :stderr_text, :started, :server_requests

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def initialize(dir, env = {}, args = [])
    @started = now
    @stdin, @stdout, @stderr, @wait = Open3.popen3(env, *LSP, *args, chdir: dir)
    @published = [] # [time, uri, version] of each publishDiagnostics
    @server_requests = []
    @id = 0
    @responses = {}
    @diagnostics = {}
    @versions = {}
    @lock = Mutex.new
    @cond = ConditionVariable.new
    @stderr_text = +""
    @reader = Thread.new { read_loop }
    @err_reader = Thread.new { @stderr.each_line { |l| @lock.synchronize { @stderr_text << l } } }
  end

  def read_loop
    loop do
      header = +""
      while (line = @stdout.gets)
        break if line == "\r\n"
        header << line
      end
      break if line.nil?
      len = header[/Content-Length:\s*(\d+)/i, 1].to_i
      msg = JSON.parse(@stdout.read(len))
      @lock.synchronize do
        if msg.key?("id") && !msg.key?("method")
          @responses[msg["id"]] = msg
        elsif msg.key?("id")
          @server_requests << msg # (workspace/applyEdit, window/showDocument: answered, kept for the tests)
          send_msg({ "jsonrpc" => "2.0", "id" => msg["id"], "result" => msg["method"] == "workspace/applyEdit" ? { "applied" => true } : { "success" => true } })
        elsif msg["method"] == "textDocument/publishDiagnostics"
          @diagnostics[msg["params"]["uri"]] = msg["params"]["diagnostics"]
          @versions[msg["params"]["uri"]] = msg["params"]["version"]
          @published << [now, msg["params"]["uri"], msg["params"]["version"].to_i]
        end
        @cond.broadcast
      end
    end
  rescue IOError
    nil
  end

  def send_msg(obj)
    body = JSON.generate(obj)
    @stdin.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
    @stdin.flush
  end

  def request(method, params, timeout: 60)
    id = (@id += 1)
    send_msg({ "jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params })
    deadline = Time.now + timeout
    @lock.synchronize do
      until @responses.key?(id)
        left = deadline - Time.now
        raise "no response to #{method} in #{timeout}s; stderr:\n#{@stderr_text}" if left <= 0
        @cond.wait(@lock, left)
      end
      @responses.delete(id)
    end
  end

  def notify(method, params)
    send_msg({ "jsonrpc" => "2.0", "method" => method, "params" => params })
  end

  # Waits until the diagnostics of uri satisfy the block; answers them.
  def wait_diagnostics(uri, timeout: 30)
    deadline = Time.now + timeout
    @lock.synchronize do
      loop do
        d = @diagnostics[uri]
        return d if d && yield(d)
        left = deadline - Time.now
        raise "diagnostics of #{uri} never matched; last: #{JSON.pretty_generate(d || [])}\nstderr:\n#{@stderr_text}" if left <= 0
        @cond.wait(@lock, left)
      end
    end
  end

  # The time the first publishDiagnostics of uri at version v or later
  # arrived (after the monotonic time since); nil after timeout seconds.
  def published_at(uri, v, since, timeout: 10)
    deadline = Time.now + timeout
    @lock.synchronize do
      loop do
        hit = @published.find { |t, u, ver| t >= since && u == uri && ver >= v }
        return hit[0] if hit
        left = deadline - Time.now
        return nil if left <= 0
        @cond.wait(@lock, left)
      end
    end
  end

  def close
    request("shutdown", nil, timeout: 10)
    notify("exit", nil)
    Timeout.timeout(10) { @wait.value }
  rescue StandardError
    Process.kill("KILL", @wait.pid) rescue nil
  end
end

def uri(rel)
  "file://" + File.join(APP, rel)
end

def range_of(d)
  r = d["range"]
  [r["start"]["line"], r["start"]["character"], r["end"]["line"], r["end"]["character"]]
end

def find_diag(list, code, text = nil)
  list.find { |d| d["code"] == code && (text.nil? || d["message"].include?(text)) }
end

# The 0-based [line, character] of `needle` (its first character, or
# after its last when at_end) in text.
def pos_of(text, needle, at_end: false)
  text.lines.each_with_index do |l, i|
    c = l.index(needle)
    return [i, at_end ? c + needle.length : c] if c
  end
  raise "#{needle} not in text"
end

POSTS_CONTROLLER_BAD = <<~RUBY
  class PostsController < ApplicationController
    before_action :set_post, only: [:show, :edit, :update, :destroy]
    before_action :load_sidebar
    layout "admin"

    def index
      @posts = Post.where(titel: "x").order(:creatd_at).to_a
    end

    def show
    end

    def new
      @post = Post.new
    end

    def edit
    end

    def create
      @post = Post.new(post_params)
      if @post.save
        redirect_to edit_pots_path(@post), notice: t("posts.nope")
      else
        render :archive, status: :unprocessable_entity
      end
    end

    def update
      redirect_to post_path(@post)
    end

    def destroy
      redirect_to posts_path
    end

    def publish
      redirect_to posts_path
    end

    private

    def set_post
      @post = Post.find(params[:id])
    end

    def post_params
      params.require(:post).permit(:title, :body, :published)
    end
  end
RUBY

POST_MODEL_BAD = <<~RUBY
  class Post < ApplicationRecord
    belongs_to :author
    belongs_to :writer
    has_many :comments, dependent: :destroy
    validates :titel, presence: true
  end
RUBY

INDEX_VIEW_BAD = <<~ERB
  <h1><%= t(".title") %> <%= t(".nope") %></h1>
  <p><%= lnk_to "New post", new_post_path %></p>
  <%= render "sidebar" %>
  <% @postz.each do |post| %>
    <%= link_to "Edit", edit_pots_path(post) %>
  <% end %>
ERB

ROUTES_BAD = <<~RUBY
  Rusp.routes do
    root "posts#index"
    resources :posts do
      resources :comments, only: [:index, :create]
    end
    get "/about", to: "pages#about", as: :about
    get "/ghost", to: "ghosts#show"
    resources :pages, only: [:index, :show]
  end
RUBY

# What VS Code says it can do, of what the quick fixes use: workspace edits
# that create files, and opening a file the server names.
EDITOR_CAPS = { "workspace" => { "applyEdit" => true, "workspaceEdit" => { "documentChanges" => true, "resourceOperations" => %w[create rename delete] } },
                "window" => { "showDocument" => { "support" => true } } }.freeze

class LspTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def self.client
    @client ||= begin
      c = LspClient.new(APP, { "RUSP_LSP_SPINEL" => "0" })
      res = c.request("initialize", { "processId" => Process.pid, "rootUri" => "file://#{APP}", "capabilities" => EDITOR_CAPS }, timeout: 120)
      @init = res
      c.notify("initialized", {})
      Minitest.after_run { c.close }
      c
    end
  end

  def self.init
    client
    @init
  end

  def client
    LspTest.client
  end

  def open(rel, text)
    client.notify("textDocument/didOpen", { "textDocument" => { "uri" => uri(rel), "languageId" => rel.end_with?(".erb") ? "erb" : "ruby", "version" => 1, "text" => text } })
  end

  def change(rel, text, version)
    client.notify("textDocument/didChange", { "textDocument" => { "uri" => uri(rel), "version" => version }, "contentChanges" => [{ "text" => text }] })
  end

  def test_a_initialize
    caps = LspTest.init["result"]["capabilities"]
    assert_equal 2, caps["textDocumentSync"]["change"] # incremental
    assert caps["completionProvider"]
    assert caps["definitionProvider"]
    assert caps["hoverProvider"]
    assert caps["documentSymbolProvider"]
    assert_equal "rusp-lsp", LspTest.init["result"]["serverInfo"]["name"]
    st = client.request("rusp/status", {})["result"]
    assert_equal APP, st["root"]
    assert_equal 3, st["models"]
    assert_equal 12, st["routes"]
  end

  def test_b_the_clean_app_has_no_diagnostics
    open("app/controllers/posts_controller.rb", File.read(File.join(APP, "app/controllers/posts_controller.rb")))
    sleep 0.5
    assert_empty(client.diagnostics[uri("app/controllers/posts_controller.rb")] || [])
    client.diagnostics.each { |u, list| assert_empty list, "#{u}: #{list.inspect}" }
  end

  def test_c_controller_mistakes
    rel = "app/controllers/posts_controller.rb"
    change(rel, POSTS_CONTROLLER_BAD, 2)
    list = client.wait_diagnostics(uri(rel)) { |d| d.size >= 8 }
    t = POSTS_CONTROLLER_BAD
    d = find_diag(list, "rusp/missing-method", "load_sidebar")
    assert d, list.inspect
    l, c = pos_of(t, "load_sidebar")
    assert_equal [l, c, l, c + 12], range_of(d)
    assert_equal 1, d["severity"]
    d = find_diag(list, "rusp/missing-layout")
    l, c = pos_of(t, "admin")
    assert_equal [l, c, l, c + 5], range_of(d)
    d = find_diag(list, "rusp/unknown-column", "titel")
    l, c = pos_of(t, "titel")
    assert_equal [l, c, l, c + 5], range_of(d)
    assert_match "Post has no column titel", d["message"]
    d = find_diag(list, "rusp/unknown-column", "creatd_at")
    l, c = pos_of(t, "creatd_at")
    assert_equal [l, c, l, c + 9], range_of(d)
    d = find_diag(list, "rusp/unknown-route-helper", "edit_pots_path")
    l, c = pos_of(t, "edit_pots_path")
    assert_equal [l, c, l, c + 14], range_of(d)
    d = find_diag(list, "rusp/missing-template", "posts/archive")
    l, c = pos_of(t, ":archive")
    assert_equal [l, c + 1, l, c + 8], range_of(d)
    d = find_diag(list, "rusp/unrouted-action", "publish")
    l, c = pos_of(t, "def publish")
    assert_equal [l, c + 4, l, c + 11], range_of(d)
    assert_equal 2, d["severity"]
    d = find_diag(list, "rusp/missing-translation", "posts.nope")
    assert_equal 2, d["severity"]
    # quick fixes
    d = find_diag(list, "rusp/unknown-column", "titel")
    acts = client.request("textDocument/codeAction", { "textDocument" => { "uri" => uri(rel) }, "range" => d["range"], "context" => { "diagnostics" => [d] } })["result"]
    fix = acts.find { |a| a["title"] == "Change to title" }
    assert fix, acts.inspect
    assert_equal "title", fix["edit"]["changes"][uri(rel)][0]["newText"]
    d = find_diag(list, "rusp/unknown-route-helper")
    acts = client.request("textDocument/codeAction", { "textDocument" => { "uri" => uri(rel) }, "range" => d["range"], "context" => { "diagnostics" => [d] } })["result"]
    assert(acts.any? { |a| a["title"] == "Change to edit_post_path" }, acts.inspect)
    d = find_diag(list, "rusp/missing-template")
    acts = client.request("textDocument/codeAction", { "textDocument" => { "uri" => uri(rel) }, "range" => d["range"], "context" => { "diagnostics" => [d] } })["result"]
    create = acts.find { |a| a["title"].start_with?("Create view app/views/posts/archive") }
    assert create, acts.inspect
    assert_equal "create", create["edit"]["documentChanges"][0]["kind"]
  end

  def test_d_live_fix_clears_the_diagnostics
    rel = "app/controllers/posts_controller.rb"
    fixed = POSTS_CONTROLLER_BAD.sub("titel", "title")
    change(rel, fixed, 3)
    list = client.wait_diagnostics(uri(rel)) { |d| d.none? { |x| x["message"].include?("titel") } }
    assert find_diag(list, "rusp/unknown-column", "creatd_at"), "the other mistakes stay"
    change(rel, File.read(File.join(APP, rel)), 4)
    client.wait_diagnostics(uri(rel)) { |d| d.empty? }
  end

  def test_e_model_mistakes
    rel = "app/models/post.rb"
    open(rel, POST_MODEL_BAD)
    list = client.wait_diagnostics(uri(rel)) { |d| d.size >= 2 }
    d = find_diag(list, "rusp/unknown-column", "titel")
    l, c = pos_of(POST_MODEL_BAD, ":titel")
    assert_equal [l, c + 1, l, c + 6], range_of(d)
    assert_equal "Change to title", client.request("textDocument/codeAction", { "textDocument" => { "uri" => uri(rel) }, "range" => d["range"], "context" => { "diagnostics" => [d] } })["result"][0]["title"]
    d = find_diag(list, "rusp/missing-model", "Writer")
    l, c = pos_of(POST_MODEL_BAD, ":writer")
    assert_equal [l, c + 1, l, c + 7], range_of(d)
    change(rel, File.read(File.join(APP, rel)), 2)
    client.wait_diagnostics(uri(rel)) { |x| x.empty? }
  end

  # What Ruby raises only on the request that reaches the line (NoMethodError,
  # NameError, ArgumentError), underlined while typing: a misspelled class
  # method on a model (`Post.ne`), a misspelled constant, a misspelled
  # method on a record the action just loaded, a scope, and the wrong
  # number of arguments; each with "did you mean" and its quick fix.
  def test_ea_undefined_calls_while_typing
    rel = "app/controllers/comments_controller.rb"
    good = File.read(File.join(APP, rel))
    bad = good.sub("Comment.create!(post_id: @post.id, body: params[:body].to_s)",
                   "c = Comment.ne\n    Commnt.count\n    @post.titel\n    Post.publishd\n    Post.find(1, 2, 3).size\n    \u{1F600}.to_s; Post.ne")
    open(rel, good)
    change(rel, bad, 2)
    list = client.wait_diagnostics(uri(rel)) { |d| d.size >= 5 }
    d = find_diag(list, "rusp/undefined-method", "'ne' for class Comment")
    assert d, list.inspect
    l, c = pos_of(bad, "Comment.ne")
    assert_equal [l, c + 8, l, c + 10], range_of(d)
    assert_equal 1, d["severity"]
    assert_match "did you mean 'new'?", d["message"]
    fix = client.request("textDocument/codeAction", { "textDocument" => { "uri" => uri(rel) }, "range" => d["range"], "context" => { "diagnostics" => [d] } })["result"]
    assert_equal "Change to new", fix[0]["title"]
    assert_equal "new", fix[0]["edit"]["changes"][uri(rel)][0]["newText"]
    d = find_diag(list, "rusp/undefined-constant", "Commnt")
    assert_match "did you mean Comment?", d["message"]
    d = find_diag(list, "rusp/undefined-method", "'titel' for an instance of Post")
    assert d, list.inspect
    assert_match "did you mean 'title'?", d["message"]
    assert find_diag(list, "rusp/undefined-method", "'publishd'")["message"].include?("did you mean 'published'?")
    # after an emoji (two UTF-16 units), the range is counted as editors count it
    d = list.find { |x| x["message"].include?("'ne' for class Post") }
    l, = pos_of(bad, "Post.ne")
    assert_equal [l, 18, l, 20], range_of(d)
    change(rel, good, 3)
    client.wait_diagnostics(uri(rel)) { |x| x.empty? }
  end

  # The diagnostics carry the document's version, as VS Code expects.
  def test_eb_diagnostics_carry_the_version
    rel = "app/controllers/pages_controller.rb"
    good = File.read(File.join(APP, rel))
    open(rel, good)
    7.times { |i| change(rel, good.sub("def about", "def about\n    Post.al#{"l" * (i % 2)}"), i + 2) }
    change(rel, good.sub("def about", "def about\n    Post.fnd(1)"), 9)
    list = client.wait_diagnostics(uri(rel)) { |d| d.any? { |x| x["message"].include?("'fnd'") } }
    assert_equal 1, list.size, list.inspect
    assert_equal 9, client.versions[uri(rel)]
    change(rel, good, 10)
    client.wait_diagnostics(uri(rel)) { |x| x.empty? }
  end

  # Severities: red for what will fail, yellow for missing pages and
  # deprecations that still work, faded for unused code; deprecations struck
  # through (tag 2), unused code faded (tag 1); the quick fixes create the
  # missing view with text and add the missing action to the controller.
  def test_ec_severities_tags_and_missing_pages
    routes = "config/routes.rb"
    rgood = File.read(File.join(APP, routes))
    rbad = rgood.sub("get \"/about\"", "get \"/contact\", to: \"pages#contact\"\n  get \"/report\", to: \"pages#report\"\n  get \"/about\"")
    open(routes, rbad)
    rel = "app/controllers/pages_controller.rb"
    good = File.read(File.join(APP, rel))
    bad = <<~RUBY
      class PagesController < ApplicationController
        before_filter :about

        def about
        end

        def report
          @count = Post.count
        end

        private

        def never_called
          1
        end
      end
    RUBY
    open(rel, bad)
    list = client.wait_diagnostics(uri(rel)) { |d| d.size >= 3 }
    d = find_diag(list, "rusp/deprecated", "before_filter")
    assert_equal [1, [2]], [d["severity"], d["tags"]], d.inspect
    fix = client.request("textDocument/codeAction", { "textDocument" => { "uri" => uri(rel) }, "range" => d["range"], "context" => { "diagnostics" => [d] } })["result"]
    assert_equal "before_action", fix[0]["edit"]["changes"][uri(rel)][0]["newText"]
    d = find_diag(list, "rusp/missing-view", "PagesController#report")
    assert_equal 2, d["severity"]
    l, c = pos_of(bad, "def report")
    assert_equal [l, c + 4, l, c + 10], range_of(d)
    fix = client.request("textDocument/codeAction", { "textDocument" => { "uri" => uri(rel) }, "range" => d["range"], "context" => { "diagnostics" => [d] } })["result"][0]
    assert_equal "Create view app/views/pages/report.html.erb", fix["title"]
    dc = fix["edit"]["documentChanges"]
    assert_equal "create", dc[0]["kind"]
    assert_match "Pages#report", dc[1]["edits"][0]["newText"]
    d = find_diag(list, "rusp/unused-method", "never_called")
    assert_equal [4, [1]], [d["severity"], d["tags"]], d.inspect
    rlist = client.wait_diagnostics(uri(routes)) { |x| find_diag(x, "rusp/missing-action", "contact") }
    d = find_diag(rlist, "rusp/missing-action", "contact")
    assert_equal 2, d["severity"]
    fix = client.request("textDocument/codeAction", { "textDocument" => { "uri" => uri(routes) }, "range" => d["range"], "context" => { "diagnostics" => [d] } })["result"][0]
    assert_equal "Add PagesController#contact", fix["title"]
    edit = fix["edit"]["changes"][uri(rel)][0]
    assert_equal pos_of(bad, "  private")[0], edit["range"]["start"]["line"], "the stub goes above private"
    assert_match "def contact", edit["newText"]
    # a model's keyword enum: deprecated, still working: yellow, struck through
    mrel = "app/models/comment.rb"
    mgood = File.read(File.join(APP, mrel))
    open(mrel, mgood.sub("  belongs_to :post", "  belongs_to :post\n  enum state: { draft: 0, shown: 1 }"))
    ml = client.wait_diagnostics(uri(mrel)) { |x| find_diag(x, "rusp/deprecated") }
    d = find_diag(ml, "rusp/deprecated")
    assert_equal [2, [2]], [d["severity"], d["tags"]]
    change(mrel, mgood, 2)
    change(rel, good, 2)
    change(routes, rgood, 2)
    client.wait_diagnostics(uri(rel)) { |x| x.empty? }
    client.wait_diagnostics(uri(routes)) { |x| x.empty? }
    client.wait_diagnostics(uri(mrel)) { |x| x.empty? }
  end

  def test_f_view_mistakes
    rel = "app/views/posts/index.html.erb"
    open(rel, INDEX_VIEW_BAD)
    list = client.wait_diagnostics(uri(rel)) { |d| d.size >= 5 }
    t = INDEX_VIEW_BAD
    d = find_diag(list, "rusp/unset-ivar", "@postz")
    l, c = pos_of(t, "@postz")
    assert_equal [l, c, l, c + 6], range_of(d)
    assert_equal 2, d["severity"]
    d = find_diag(list, "rusp/unknown-helper", "lnk_to")
    l, c = pos_of(t, "lnk_to")
    assert_equal [l, c, l, c + 6], range_of(d)
    assert_equal 1, d["severity"]
    d = find_diag(list, "rusp/missing-partial", "posts/sidebar")
    l, c = pos_of(t, "sidebar")
    assert_equal [l, c, l, c + 7], range_of(d)
    d = find_diag(list, "rusp/unknown-route-helper", "edit_pots_path")
    l, c = pos_of(t, "edit_pots_path")
    assert_equal [l, c, l, c + 14], range_of(d)
    d = find_diag(list, "rusp/missing-translation", "posts.index.nope")
    l, c = pos_of(t, ".nope")
    assert_equal [l, c, l, c + 5], range_of(d)
    refute find_diag(list, "rusp/missing-translation", "posts.index.title"), "the lazy key that exists"
    # the quick fix creates the partial; the file event re-indexes the views
    sidebar = File.join(APP, "app/views/posts/_sidebar.html.erb")
    File.write(sidebar, "<aside></aside>\n")
    client.notify("workspace/didChangeWatchedFiles", { "changes" => [{ "uri" => uri("app/views/posts/_sidebar.html.erb"), "type" => 1 }] })
    client.wait_diagnostics(uri(rel)) { |x| !find_diag(x, "rusp/missing-partial") && find_diag(x, "rusp/unknown-helper") }
    File.delete(sidebar)
    client.notify("workspace/didChangeWatchedFiles", { "changes" => [{ "uri" => uri("app/views/posts/_sidebar.html.erb"), "type" => 3 }] })
    client.wait_diagnostics(uri(rel)) { |x| find_diag(x, "rusp/missing-partial") }
    change(rel, File.read(File.join(APP, rel)), 2)
    client.wait_diagnostics(uri(rel)) { |x| x.empty? }
  end

  # The quick fixes on warnings: each creates what is missing, with what
  # `rusp generate` writes, or edits the file that should change; a created
  # file is opened (window/showDocument). A client whose edits can't create
  # files gets a command instead: the server writes the file.
  def test_ga_quick_fixes
    acts = lambda do |cl, rel, d|
      cl.request("textDocument/codeAction", { "textDocument" => { "uri" => uri(rel) }, "range" => d["range"], "context" => { "diagnostics" => [d] } })["result"]
    end
    # an action no route reaches: "Add route" (a GET line in config/routes.rb) and "Make publish private"
    rel = "app/controllers/posts_controller.rb"
    open(rel, POSTS_CONTROLLER_BAD)
    list = client.wait_diagnostics(uri(rel)) { |d| find_diag(d, "rusp/unrouted-action", "publish") }
    a = acts.(client, rel, find_diag(list, "rusp/unrouted-action", "publish"))
    route = a.find { |x| x["title"] == "Add route get \"/posts/publish\", to: \"posts#publish\"" }
    assert route, a.map { |x| x["title"] }.inspect
    e = route["edit"]["changes"][uri("config/routes.rb")][0]
    routes = File.read(File.join(APP, "config/routes.rb"))
    assert_equal routes.lines.rindex { |l| l.start_with?("end") }, e["range"]["start"]["line"], "above the routes' last end"
    assert_equal "  get \"/posts/publish\", to: \"posts#publish\"\n", e["newText"]
    priv = a.find { |x| x["title"] == "Make publish private" }
    edits = priv["edit"]["changes"][uri(rel)]
    assert_equal 2, edits.size
    l = pos_of(POSTS_CONTROLLER_BAD, "def publish")[0]
    assert_equal [l, 0], [edits[0]["range"]["start"]["line"], edits[0]["range"]["start"]["character"]]
    assert_equal "", edits[0]["newText"]
    assert_equal pos_of(POSTS_CONTROLLER_BAD, "  private")[0] + 1, edits[1]["range"]["start"]["line"], "moved below private"
    assert_match(/\A\n  def publish\n    redirect_to posts_path\n  end\n\z/, edits[1]["newText"])
    # respond_to with a bare format.html and format.turbo_stream: both templates
    rel2 = "app/controllers/pages_controller.rb"
    pages = File.read(File.join(APP, rel2))
    open(rel2, pages.sub("  def about\n", "  def report\n    respond_to do |format|\n      format.html\n      format.turbo_stream\n    end\n  end\n\n  def about\n"))
    routes_more = routes.sub(/^end/, "  get \"/report\", to: \"pages#report\"\nend")
    open("config/routes.rb", routes_more)
    pl = client.wait_diagnostics(uri(rel2)) { |d| find_diag(d, "rusp/missing-view", "report") }
    a = acts.(client, rel2, find_diag(pl, "rusp/missing-view", "report"))
    assert_equal ["Create view app/views/pages/report.html.erb", "Create view app/views/pages/report.turbo_stream.erb"], a.map { |x| x["title"] }
    assert_equal({ "title" => "Open app/views/pages/report.html.erb", "command" => "rusp.lsp.open", "arguments" => [uri("app/views/pages/report.html.erb")] }, a[0]["command"])
    assert_match "turbo_stream.replace", a[1]["edit"]["documentChanges"][1]["edits"][0]["newText"]
    change(rel2, pages, 2)
    change(rel, File.read(File.join(APP, rel)), 2)
    # a route to a controller that doesn't exist: the controller, with every action routed to it
    rr = "config/routes.rb"
    change(rr, ROUTES_BAD, 2)
    rl = client.wait_diagnostics(uri(rr)) { |d| find_diag(d, "rusp/missing-controller", "GhostsController") }
    a = acts.(client, rr, find_diag(rl, "rusp/missing-controller", "GhostsController"))
    assert_equal "Create controller app/controllers/ghosts_controller.rb", a[0]["title"]
    text = a[0]["edit"]["documentChanges"][1]["edits"][0]["newText"]
    assert_match(/\Aclass GhostsController < ApplicationController\n  def \w+\n  end\n/, text)
    assert_equal "rusp.lsp.open", a[0]["command"]["command"]
    change(rr, routes, 3)
    # an unknown constant close to one: "Replace with Comment"
    mrel = "app/controllers/comments_controller.rb"
    open(mrel, File.read(File.join(APP, mrel)).sub("Comment.create!(post_id: @post.id, body: params[:body].to_s)", "Commnt.count"))
    ml = client.wait_diagnostics(uri(mrel)) { |d| find_diag(d, "rusp/undefined-constant", "Commnt") }
    a = acts.(client, mrel, find_diag(ml, "rusp/undefined-constant", "Commnt"))
    assert_equal "Replace with Comment", a[0]["title"]
    assert_equal "Comment", a[0]["edit"]["changes"][uri(mrel)][0]["newText"]
    change(mrel, File.read(File.join(APP, mrel)), 2)
    # a missing partial: "Create partial ..."
    vrel = "app/views/posts/index.html.erb"
    open(vrel, INDEX_VIEW_BAD)
    vl = client.wait_diagnostics(uri(vrel)) { |d| find_diag(d, "rusp/missing-partial", "posts/sidebar") }
    a = acts.(client, vrel, find_diag(vl, "rusp/missing-partial", "posts/sidebar"))
    assert_equal "Create partial app/views/posts/_sidebar.html.erb", a[0]["title"]
    change(vrel, File.read(File.join(APP, vrel)), 2)
    # a client that can't create files: the command, which the server carries out
    c2 = LspClient.new(APP, { "RUSP_LSP_SPINEL" => "0" })
    c2.request("initialize", { "processId" => nil, "rootUri" => "file://#{APP}", "capabilities" => {} }, timeout: 60)
    c2.notify("initialized", {})
    c2.notify("textDocument/didOpen", { "textDocument" => { "uri" => uri(vrel), "languageId" => "erb", "version" => 1, "text" => INDEX_VIEW_BAD } })
    vl = c2.wait_diagnostics(uri(vrel)) { |d| find_diag(d, "rusp/missing-partial", "posts/sidebar") }
    a = acts.(c2, vrel, find_diag(vl, "rusp/missing-partial", "posts/sidebar"))
    refute a[0].key?("edit")
    assert_equal "rusp.lsp.applyFix", a[0]["command"]["command"]
    sidebar = File.join(APP, "app/views/posts/_sidebar.html.erb")
    begin
      c2.request("workspace/executeCommand", { "command" => a[0]["command"]["command"], "arguments" => a[0]["command"]["arguments"] })
      assert_equal "<%# app/views/posts/_sidebar.html.erb %>\n", File.read(sidebar)
      c2.wait_diagnostics(uri(vrel)) { |d| !find_diag(d, "rusp/missing-partial", "posts/sidebar") }
      assert_empty c2.server_requests.select { |m| m["method"] == "window/showDocument" }, "a client that didn't say it opens files isn't asked to"
    ensure
      File.delete(sidebar) if File.exist?(sidebar)
      c2.close
    end
  end

  def test_g_route_mistakes
    rel = "config/routes.rb"
    open(rel, ROUTES_BAD)
    list = client.wait_diagnostics(uri(rel)) { |d| d.size >= 2 }
    d = find_diag(list, "rusp/missing-controller", "GhostsController")
    l, c = pos_of(ROUTES_BAD, "get \"/ghost\"")
    assert_equal l, range_of(d)[0]
    assert_equal c, range_of(d)[1]
    assert_equal 2, d["severity"]
    d = find_diag(list, "rusp/missing-action", "PagesController")
    assert_match "index, show", d["message"]
    change(rel, File.read(File.join(APP, rel)), 2)
    client.wait_diagnostics(uri(rel)) { |x| x.empty? }
  end

  def labels(rel, text, line, ch)
    open(rel, text)
    res = client.request("textDocument/completion", { "textDocument" => { "uri" => uri(rel) }, "position" => { "line" => line, "character" => ch } })
    res["result"]["items"].map { |i| i["label"] }
  end

  def test_h_completion
    ctrl = File.read(File.join(APP, "app/controllers/posts_controller.rb"))
    t = ctrl.sub("@posts = Post.published.to_a", "@posts = Post.where(")
    l, c = pos_of(t, "Post.where(", at_end: true)
    assert_includes labels("app/controllers/posts_controller.rb", t, l, c), "title: "
    t = ctrl.sub("@posts = Post.published.to_a", "@posts = Post.order(:")
    l, c = pos_of(t, "Post.order(:", at_end: true)
    got = labels("app/controllers/posts_controller.rb", t, l, c)
    assert_includes got, "created_at"
    assert_includes got, "author_id"
    t = ctrl.sub("before_action :set_post", "before_action :")
    l, c = pos_of(t, "before_action :", at_end: true)
    assert_includes labels("app/controllers/posts_controller.rb", t, l, c), "set_post"
    open("app/controllers/posts_controller.rb", ctrl)

    v = "<%= render \"\" %>\n<%= @post. %>\n<%= t(\"posts. %>\n<%= edit_ %>\n<%= @ %>\n"
    got = labels("app/views/posts/show.html.erb", v, 0, 12)
    assert_includes got, "form"
    got = labels("app/views/posts/show.html.erb", v, 1, 10)
    %w[title body author comments summary].each { |x| assert_includes got, x }
    got = labels("app/views/posts/show.html.erb", v, 2, 13)
    assert_includes got, "posts.created"
    got = labels("app/views/posts/show.html.erb", v, 3, 9)
    assert_includes got, "edit_post_path"
    assert_includes got, "link_to"
    assert_includes got, "page_title"
    got = labels("app/views/posts/show.html.erb", v, 4, 5)
    assert_includes got, "@post"
    open("app/views/posts/show.html.erb", File.read(File.join(APP, "app/views/posts/show.html.erb")))

    r = File.read(File.join(APP, "config/routes.rb")).sub("to: \"pages#about\"", "to: \"posts#")
    l, c = pos_of(r, "to: \"posts#", at_end: true)
    got = labels("config/routes.rb", r, l, c)
    assert_includes got, "posts#index"
    assert_includes got, "posts#create"
    open("config/routes.rb", File.read(File.join(APP, "config/routes.rb")))

    m = "class Post < ApplicationRecord\n  has_\n  validates :\nend\n"
    got = labels("app/models/post.rb", m, 1, 6)
    assert_includes got, "has_many"
    assert_includes got, "has_one"
    got = labels("app/models/post.rb", m, 2, 13)
    assert_includes got, "title"
    assert_includes got, "published"
    open("app/models/post.rb", File.read(File.join(APP, "app/models/post.rb")))
  end

  def definition(rel, text, needle, offset = 1)
    open(rel, text)
    l, c = pos_of(text, needle)
    res = client.request("textDocument/definition", { "textDocument" => { "uri" => uri(rel) }, "position" => { "line" => l, "character" => c + offset } })["result"]
    (res || []).map { |x| [x["uri"].delete_prefix("file://").delete_prefix(APP + "/"), x["range"]["start"]["line"]] }
  end

  def test_i_definition
    ctrl = File.read(File.join(APP, "app/controllers/posts_controller.rb"))
    assert_equal [["app/models/post.rb", 0]], definition("app/controllers/posts_controller.rb", ctrl, "Post.new")
    set_post = ctrl.lines.index { |l| l.include?("def set_post") }
    assert_equal [["app/controllers/posts_controller.rb", set_post]], definition("app/controllers/posts_controller.rb", ctrl, "set_post")
    routes = File.read(File.join(APP, "config/routes.rb"))
    assert_equal [["config/routes.rb", 2]], definition("app/controllers/posts_controller.rb", ctrl, "post_path")
    assert_equal [["app/controllers/pages_controller.rb", 1]], definition("config/routes.rb", routes, "pages#about")
    assert_equal [["app/controllers/posts_controller.rb", 0]], definition("config/routes.rb", routes, ":posts")
    new_view = File.read(File.join(APP, "app/views/posts/new.html.erb"))
    assert_equal [["app/views/posts/_form.html.erb", 0]], definition("app/views/posts/new.html.erb", new_view, "\"form\"")
    model = File.read(File.join(APP, "app/models/post.rb"))
    assert_equal [["app/models/comment.rb", 0]], definition("app/models/post.rb", model, ":comments")
    loc = definition("app/models/post.rb", model, ":title")
    assert_equal "db/migrate/20261226000002_create_posts.rb", loc[0][0]
    assert_equal 2, loc[0][1]
    index = File.read(File.join(APP, "app/views/posts/index.html.erb"))
    assert_equal [["config/locales/en.yml", 4]], definition("app/views/posts/index.html.erb", index, ".title", 2)
  end

  def test_j_hover_and_symbols
    ctrl = File.read(File.join(APP, "app/controllers/posts_controller.rb"))
    open("app/controllers/posts_controller.rb", ctrl)
    l, c = pos_of(ctrl, "posts_path")
    h = client.request("textDocument/hover", { "textDocument" => { "uri" => uri("app/controllers/posts_controller.rb") }, "position" => { "line" => l, "character" => c + 2 } })["result"]
    assert_match "GET /posts", h["contents"]["value"]
    assert_match "posts#index", h["contents"]["value"]
    l, c = pos_of(ctrl, "Post.new")
    h = client.request("textDocument/hover", { "textDocument" => { "uri" => uri("app/controllers/posts_controller.rb") }, "position" => { "line" => l, "character" => c + 1 } })["result"]
    assert_match "table `posts`", h["contents"]["value"]
    assert_match "`title` string", h["contents"]["value"]
    syms = client.request("textDocument/documentSymbol", { "textDocument" => { "uri" => uri("app/controllers/posts_controller.rb") } })["result"]
    assert_equal "PostsController", syms[0]["name"]
    names = syms[0]["children"].map { |s| s["name"] }
    %w[index show new edit create update destroy set_post post_params].each { |n| assert_includes names, n }
    assert_includes names, "before_action :set_post"
  end

  # The checks of one file on every keystroke: under 50 ms on a
  # Campfire-sized app (examples/campfire: 15 models, 36 controllers, 41
  # templates). Process CPU time, which a loaded machine does not inflate;
  # the wall time is printed beside it.
  def test_k_timing_on_campfire
    out, st = Open3.capture2e(*LSP, "--check", File.join(ROOT, "examples/campfire"), "--time")
    assert st.success?, out
    line = out.lines.find { |l| l.start_with?("index:") }
    puts "\n  campfire: #{line}"
    cpu = line[/slowest ([\d.]+)ms cpu/, 1].to_f
    assert cpu < 50.0, line
  end

  # What the editor waits for, on the Campfire-sized app: a keystroke that
  # adds or removes a mistake (a model, a controller, a template) gets its
  # diagnostics well under 100 ms at the 95th percentile, however many
  # other files it touches (they are checked after it, in the background);
  # a completion answers as fast; and the first file opened gets its
  # diagnostics within a second of the server's start. Wall times, on a
  # machine that may be busy: the limits are several times what an idle
  # one takes (about 5 ms a keystroke, 0.2 s to the first diagnostics).
  def test_ka_latency_on_campfire
    dir = File.join(WORK, "campfire")
    FileUtils.cp_r(File.join(ROOT, "examples/campfire"), dir)
    FileUtils.rm_rf(File.join(dir, "build"))
    u = ->(rel) { "file://" + File.join(dir, rel) }
    c = LspClient.new(dir, { "RUSP_LSP_SPINEL" => "0" })
    c.request("initialize", { "processId" => nil, "rootUri" => "file://#{dir}", "capabilities" => {} }, timeout: 60)
    c.notify("initialized", {})
    model = "app/models/message.rb"
    mtext = File.read(File.join(dir, model))
    c.notify("textDocument/didOpen", { "textDocument" => { "uri" => u.(model), "languageId" => "ruby", "version" => 1, "text" => mtext.sub("belongs_to :room", "belongs_to :roomx") } })
    first = c.published_at(u.(model), 1, c.started, timeout: 60)
    refute_nil first, "no diagnostics for the first file opened"
    cold = (first - c.started) * 1000.0
    edits = { "model" => [model, "belongs_to :room"],
              "controller" => ["app/controllers/rooms_controller.rb", "Membership.where(user_id"],
              "view" => ["app/views/rooms/show.html.erb", "render \"rooms/show/nav"] }
    texts = {}
    versions = Hash.new(1)
    edits.each_value do |rel, _|
      texts[rel] = File.read(File.join(dir, rel))
      next if rel == model
      c.notify("textDocument/didOpen", { "textDocument" => { "uri" => u.(rel), "languageId" => rel.end_with?(".erb") ? "erb" : "ruby", "version" => 1, "text" => texts[rel] } })
    end
    c.notify("textDocument/didChange", { "textDocument" => { "uri" => u.(model), "version" => (versions[model] += 1) }, "contentChanges" => [{ "text" => texts[model] }] })
    sleep 1 # the startup's background checks
    times = Hash.new { |h, k| h[k] = [] }
    20.times do |round|
      edits.each do |kind, (rel, needle)|
        line, col = pos_of(texts[rel], needle, at_end: true)
        [["x", col], ["", col + 1]].each do |repl, to|
          v = (versions[rel] += 1)
          t0 = c.now
          c.notify("textDocument/didChange", { "textDocument" => { "uri" => u.(rel), "version" => v },
                                               "contentChanges" => [{ "range" => { "start" => { "line" => line, "character" => col }, "end" => { "line" => line, "character" => to } }, "text" => repl }] })
          t = c.published_at(u.(rel), v, t0)
          refute_nil t, "#{kind}: no diagnostics for version #{v}\n#{c.stderr_text}"
          times[kind] << (t - t0) * 1000.0
          sleep(round % 5 == 4 ? 0.6 : 0.05) # typing, and now and then a pause (the background checks run)
        end
      end
    end
    rel = "app/controllers/rooms_controller.rb"
    typed = texts[rel].sub("    @body_class = \"sidebar\"\n", "    @body_class = \"sidebar\"\n    Message.\n")
    c.notify("textDocument/didChange", { "textDocument" => { "uri" => u.(rel), "version" => (versions[rel] += 1) }, "contentChanges" => [{ "text" => typed }] })
    line, col = pos_of(typed, "    Message.", at_end: true)
    20.times do
      t0 = c.now
      res = c.request("textDocument/completion", { "textDocument" => { "uri" => u.(rel) }, "position" => { "line" => line, "character" => col } })
      times["completion"] << (c.now - t0) * 1000.0
      refute_empty res["result"]["items"]
      sleep 0.03
    end
    c.close
    pct = ->(a, q) { a.sort[[(a.size * q).ceil - 1, 0].max] }
    report = times.map { |k, a| format("%s p50 %.1f p95 %.1f max %.1f ms", k, pct.(a, 0.5), pct.(a, 0.95), a.max) }.join("; ")
    puts "\n  latency on campfire: first diagnostics #{cold.round}ms after start; #{report}"
    times.each { |k, a| assert_operator pct.(a, 0.95), :<, 100.0, "#{k}: #{report}" }
    assert_operator cold, :<, 1000.0, "first diagnostics #{cold.round}ms after the server started"
  end

  # Mistakes an example makes on purpose, as "<app>: <file>:<line>: ... [rule]"
  # patterns: rails_parity runs `Post.new(nope: 1)` and `Post.where(nope: 1)`
  # to compare the error for an unknown attribute and column with Rails'.
  EXPECTED_EXAMPLE_ERRORS = [
    %r{\Arails_parity: app/models/parity_script\.rb:20[34]:\d+: error: Post has no column nope .*\[rusp/unknown-column\]\z}
  ].freeze

  # Every example app, and a new app with what the generators write: no
  # errors (apps that build have no mistakes to find), apart from the ones
  # an example makes on purpose (EXPECTED_EXAMPLE_ERRORS).
  def test_l_no_false_positives_on_the_examples
    gen = File.join(WORK, "gen")
    FileUtils.mkdir_p(gen)
    env = { "RUSP_SKIP_SPINEL_CHECK" => "1" }
    Open3.capture2e(env, RUSP, "new", "shop", chdir: gen)
    shop = File.join(gen, "shop")
    [%w[generate scaffold Product name:string price:integer available:boolean], %w[generate scaffold Order product:references quantity:integer],
     %w[generate authentication], %w[generate api Widget name:string], %w[generate mailer Orders confirmation], %w[generate admin],
     %w[generate component Badge label tone], %w[generate live Clock]].each { |a| Open3.capture2e(env, RUSP, *a, chdir: shop) }
    dirs = Dir.glob(File.join(ROOT, "examples/*")).sort + [shop]
    dirs.each do |dir|
      next unless File.exist?(File.join(dir, "config/routes.rb")) || File.exist?(File.join(dir, "app.rb"))
      out, = Open3.capture2e(*LSP, "--check", dir)
      app = File.basename(dir)
      errors = out.lines.select { |l| l.include?(": error: ") }
      errors.reject! { |l| EXPECTED_EXAMPLE_ERRORS.any? { |re| re.match?("#{app}: #{l.chomp}") } }
      assert_empty errors, "#{app}:\n#{out}"
    end
  end

  # A workspace that holds apps (a repository with several, like Rusp's
  # own): the first file opened from an app makes that app the root.
  def test_n_a_folder_of_apps
    c = LspClient.new(WORK, { "RUSP_LSP_SPINEL" => "0" })
    c.request("initialize", { "processId" => Process.pid, "rootUri" => "file://#{WORK}", "capabilities" => {} }, timeout: 120)
    c.notify("initialized", {})
    assert_equal 0, c.request("rusp/status", {})["result"]["models"]
    c.notify("textDocument/didOpen", { "textDocument" => { "uri" => uri("app/models/post.rb"), "languageId" => "ruby", "version" => 1, "text" => POST_MODEL_BAD } })
    list = c.wait_diagnostics(uri("app/models/post.rb")) { |d| d.size >= 2 }
    assert find_diag(list, "rusp/missing-model", "Writer")
    assert_equal APP, c.request("rusp/status", {})["result"]["root"]
    c.close
  end

  # Spinel's results on save, mapped back to the app: a stand-in for spinel
  # (--spinel) answers as `spinel tmp/rusp/main.rb --emit-types` does, about
  # the copy the server analyzes (tmp/rusp/lsp/<app>/): a refusal in a
  # controller (placed at the name it quotes), one in a compiled template
  # (tmp/rusp/views.rb, placed in the template), a warning on stderr, a
  # widened slot (a hint) and inferred types (hover).
  def test_m_spinel_results_mapped
    dir = File.join(WORK, "mapped_app")
    FileUtils.cp_r(File.join(ROOT, "test/fixtures/lsp_app"), dir)
    fake = File.join(WORK, "fake_spinel")
    File.write(fake, <<~'SH')
      #!/usr/bin/env ruby
      # spinel tmp/rusp/main.rb --emit-types, in the server's copy of the app
      require "json"
      root = Dir.pwd
      ctrl = File.join(root, "app/controllers/pages_controller.rb")
      line = File.readlines(ctrl).index { |l| l.include?("def about") } + 1
      views = File.readlines(File.join(root, "tmp/rusp/views.rb"))
      vline = views.index { |l| l.start_with?("  def __v_posts_show(") } + 3
      diags = [
        { "file" => ctrl, "line" => line + 1, "col" => 0, "severity" => "error", "message" => "undefined method 'lenght' for an instance of String (NoMethodError)" },
        { "file" => File.join(root, "tmp/rusp/views.rb"), "line" => vline, "col" => 0, "severity" => "error", "message" => "undefined method 'bodyy' for an instance of Post (NoMethodError)" },
        { "file" => ctrl, "line" => line, "col" => 2, "end_line" => line, "end_col" => 11, "severity" => "warning", "method" => "about", "slot" => "return", "message" => "Spinel: the return of `about` widened to untyped (boxed poly slow path)" }
      ]
      types = [
        { "file" => ctrl, "line" => line + 1, "col" => 4, "end_line" => line + 1, "end_col" => 28, "kind" => "InstanceVariableWriteNode", "name" => "@size", "type" => "int", "rbs" => "Integer", "nullable" => false },
        { "file" => "/elsewhere/lib/rusp/x.rb", "line" => 1, "col" => 0, "end_line" => 1, "end_col" => 3, "kind" => "CallNode", "name" => "x", "rbs" => "String" }
      ]
      File.open(File.join(root, "tmp/rusp/main.types.json"), "w") do |f|
        f.puts "{"
        f.puts "  \"types\": ["
        f.puts types.map { |t| "    " + JSON.generate(t) }.join(",\n")
        f.puts "  ],"
        f.puts "  \"diagnostics\": ["
        f.puts diags.map { |t| "    " + JSON.generate(t) }.join(",\n")
        f.puts "  ],"
        f.puts "  \"codegen\": []"
        f.puts "}"
      end
      warn "spinel: #{ctrl}:#{line + 2}: warning: uninitialized constant Sidebar: defined nowhere in the program (raises NameError when reached)"
      warn "Wrote tmp/rusp/main.types.json"
      exit 1
    SH
    File.chmod(0o755, fake)
    rel = "app/controllers/pages_controller.rb"
    path = File.join(dir, rel)
    File.write(path, File.read(path).sub("def about\n", "def about\n    @size = \"about\".lenght\n    Sidebar\n"))
    show = File.join(dir, "app/views/posts/show.html.erb")
    File.write(show, File.read(show).sub("@post.body", "@post.bodyy"))
    c = LspClient.new(dir, { "RUSP_LSP_DEBOUNCE_MS" => "50", "RUSP_LSP_LOG" => File.join(WORK, "mapped.log") }, ["--spinel", fake])
    c.request("initialize", { "processId" => Process.pid, "rootUri" => "file://#{dir}", "capabilities" => {} }, timeout: 120)
    c.notify("initialized", {})
    u = "file://#{path}"
    text = File.read(path)
    list = c.wait_diagnostics(u, timeout: 300) { |d| d.count { |x| x["source"] == "spinel" } >= 3 }
    d = list.find { |x| x["message"].include?("lenght") }
    l = text.lines.index { |x| x.include?("lenght") }
    col = text.lines[l].index("lenght")
    assert_equal [l, col, l, col + 6], range_of(d)
    assert_equal 1, d["severity"]
    d = list.find { |x| x["message"].include?("Sidebar") }
    l2 = text.lines.index { |x| x.include?("Sidebar") }
    assert_equal 2, d["severity"]
    assert_equal [l2, 4, l2, 11], range_of(d)
    d = list.find { |x| x["code"] == "spinel/widened" }
    assert_equal 4, d["severity"]
    vu = "file://#{show}"
    vl = c.wait_diagnostics(vu, timeout: 60) { |x| x.any? { |y| y["source"] == "spinel" } }
    d = vl.find { |x| x["message"].include?("bodyy") }
    st = File.read(show)
    l3 = st.lines.index { |x| x.include?("bodyy") }
    c3 = st.lines[l3].index("bodyy")
    assert_equal [l3, c3, l3, c3 + 5], range_of(d)
    h = c.request("textDocument/hover", { "textDocument" => { "uri" => u }, "position" => { "line" => l, "character" => text.lines[l].index("@size") + 2 } })["result"]
    assert_match "@size: Integer", h["contents"]["value"]
    assert_match "Spinel's inferred type", h["contents"]["value"]
    # a save while the analysis is queued starts it over (one run, the latest)
    c.notify("textDocument/didSave", { "textDocument" => { "uri" => u } })
    c.notify("textDocument/didSave", { "textDocument" => { "uri" => u } })
    c.wait_diagnostics(u, timeout: 120) { |x| x.count { |y| y["source"] == "spinel" } >= 3 }
    c.close
  end

  # The real Spinel, end to end: the server copies the app, writes its
  # sources and runs `spinel --emit-types` on them; a syntax error in a
  # controller comes back at its place (Spinel stops at the parse, so this
  # takes seconds, not a whole analysis).
  def test_o_spinel_end_to_end
    skip "RUSP_LSP_TEST_SPINEL=0" if ENV["RUSP_LSP_TEST_SPINEL"] == "0"
    dir = File.join(WORK, "spinel_app")
    FileUtils.cp_r(File.join(ROOT, "test/fixtures/lsp_app"), dir)
    rel = "app/controllers/pages_controller.rb"
    path = File.join(dir, rel)
    File.write(path, File.read(path).sub("def about\n", "def about\n    @size = [1, 2\n"))
    c = LspClient.new(dir, { "RUSP_LSP_DEBOUNCE_MS" => "50" })
    c.request("initialize", { "processId" => Process.pid, "rootUri" => "file://#{dir}", "capabilities" => {} }, timeout: 120)
    c.notify("initialized", {})
    u = "file://#{path}"
    t0 = Time.now
    list = c.wait_diagnostics(u, timeout: 1800) { |d| d.any? { |x| x["source"] == "spinel" && x["severity"] == 1 } }
    puts "\n  Spinel's verdict on the fixture app: #{(Time.now - t0).round(1)}s after startup"
    d = list.find { |x| x["source"] == "spinel" && x["severity"] == 1 }
    text = File.read(path)
    l = text.lines.index { |x| x.include?("[1, 2") }
    assert_includes (l..l + 2).to_a, range_of(d)[0], d.inspect
    assert_match(/expected|unexpected/, d["message"])
    c.close
  end

  # The rest of the protocol, each request under a time budget: incremental
  # sync, references, rename, workspace symbols, folding, selection ranges,
  # signature help, document links, code lenses, semantic tokens, the call
  # hierarchy, formatting and inlay hints.
  BUDGET = 0.5 # seconds of wall time per request on a loaded machine

  def timed(method, params)
    t = Time.now
    r = client.request(method, params)
    assert_operator Time.now - t, :<, BUDGET, "#{method} took #{Time.now - t}s"
    assert_nil r["error"], "#{method}: #{r["error"].inspect}"
    r["result"]
  end

  def td(rel)
    { "uri" => uri(rel) }
  end

  def test_p_the_rest_of_the_protocol
    caps = LspTest.init["result"]["capabilities"]
    %w[referencesProvider renameProvider workspaceSymbolProvider foldingRangeProvider selectionRangeProvider signatureHelpProvider
       documentLinkProvider codeLensProvider inlayHintProvider callHierarchyProvider documentFormattingProvider semanticTokensProvider
       typeDefinitionProvider implementationProvider].each { |k| assert caps[k], k }
    assert_equal 2, caps["textDocumentSync"]["change"]

    # incremental sync: an edit by range, then its undo
    rel = "app/controllers/pages_controller.rb"
    good = File.read(File.join(APP, rel))
    open(rel, good)
    l, = pos_of(good, "def about")
    client.notify("textDocument/didChange", { "textDocument" => { "uri" => uri(rel), "version" => 20 },
                                              "contentChanges" => [{ "range" => { "start" => { "line" => l + 1, "character" => 0 }, "end" => { "line" => l + 1, "character" => 0 } }, "text" => "    Post.ne\n" }] })
    d = client.wait_diagnostics(uri(rel)) { |x| find_diag(x, "rusp/undefined-method", "'ne'") }
    assert_equal [l + 1, 9, l + 1, 11], range_of(find_diag(d, "rusp/undefined-method"))
    client.notify("textDocument/didChange", { "textDocument" => { "uri" => uri(rel), "version" => 21 },
                                              "contentChanges" => [{ "range" => { "start" => { "line" => l + 1, "character" => 0 }, "end" => { "line" => l + 2, "character" => 0 } }, "text" => "" }] })
    client.wait_diagnostics(uri(rel)) { |x| x.empty? }

    ctrl = "app/controllers/posts_controller.rb"
    ctext = File.read(File.join(APP, ctrl))
    open(ctrl, ctext)
    # references: set_post in its before_action and its def
    l, c = pos_of(ctext, "def set_post")
    refs = timed("textDocument/references", { "textDocument" => td(ctrl), "position" => { "line" => l, "character" => c + 5 }, "context" => { "includeDeclaration" => true } })
    assert_operator refs.size, :>=, 2
    assert(refs.any? { |r| r["range"]["start"]["line"] == pos_of(ctext, "before_action :set_post")[0] }, refs.inspect)
    # rename @post: the controller and its views
    l, c = pos_of(ctext, "@post = Post.new")
    prep = timed("textDocument/prepareRename", { "textDocument" => td(ctrl), "position" => { "line" => l, "character" => c + 2 } })
    assert_equal "@post", prep["placeholder"]
    edit = timed("textDocument/rename", { "textDocument" => td(ctrl), "position" => { "line" => l, "character" => c + 2 }, "newName" => "article" })
    assert edit["changes"][uri("app/views/posts/show.html.erb")], edit["changes"].keys.inspect
    assert(edit["changes"][uri(ctrl)].all? { |e| e["newText"] == "@article" })
    # renaming a column: every use, and a migration that renames it
    l, c = pos_of(ctext, ":title")
    edit = timed("textDocument/rename", { "textDocument" => td(ctrl), "position" => { "line" => l, "character" => c + 2 }, "newName" => "headline" })
    dc = edit["documentChanges"]
    mig = dc.find { |x| x["kind"] == "create" }
    assert_match %r{db/migrate/\d{14}_rename_title_to_headline_in_posts\.rb\z}, mig["uri"]
    body = dc.find { |x| x["textDocument"] && x["textDocument"]["uri"] == mig["uri"] }["edits"][0]["newText"]
    assert_match "rename_column :posts, :title, :headline", body
    assert(dc.any? { |x| x["textDocument"] && x["textDocument"]["uri"] == uri("app/views/posts/show.html.erb") }, "the views use it")
    # workspace symbols
    syms = timed("workspace/symbol", { "query" => "PostsCon" })
    assert(syms.any? { |x| x["name"] == "PostsController" && x["kind"] == 5 }, syms.inspect)
    # folding and selection ranges
    folds = timed("textDocument/foldingRange", { "textDocument" => td(ctrl) })
    assert(folds.any? { |f| f["startLine"] == 0 }, folds.inspect)
    l, c = pos_of(ctext, "Post.published")
    sel = timed("textDocument/selectionRange", { "textDocument" => td(ctrl), "positions" => [{ "line" => l, "character" => c + 1 }] })
    assert_equal [l, c, l, c + 4], range_of(sel[0])
    assert sel[0]["parent"]["parent"], "the line, then the method"
    # signature help inside a call to a method the app defines
    sig_text = good.sub("def about", "def greet(name, punct = \"!\")\n  end\n\n  def about\n    greet(\"a\", ")
    change(rel, sig_text, 22)
    l, c = pos_of(sig_text, "greet(\"a\", ", at_end: true)
    sh = timed("textDocument/signatureHelp", { "textDocument" => td(rel), "position" => { "line" => l, "character" => c } })
    assert_equal "greet(name, punct = \"!\")", sh["signatures"][0]["label"]
    assert_equal 1, sh["activeParameter"]
    change(rel, good, 23)
    # document links: render "form" -> the partial
    view = "app/views/posts/edit.html.erb"
    open(view, File.read(File.join(APP, view)))
    dl = timed("textDocument/documentLink", { "textDocument" => td(view) })
    assert(dl.any? { |x| x["target"].end_with?("app/views/posts/_form.html.erb") }, dl.inspect)
    # code lenses: an action's routes
    cl = timed("textDocument/codeLens", { "textDocument" => td(ctrl) })
    assert(cl.any? { |x| x["command"]["title"].include?("GET /posts") }, cl.inspect)
    # semantic tokens
    st = timed("textDocument/semanticTokens/full", { "textDocument" => td(ctrl) })
    assert_operator st["data"].size, :>, 0
    assert_equal 0, st["data"].size % 5
    # call hierarchy: post_params is called by create and update
    l, c = pos_of(ctext, "def post_params")
    items = timed("textDocument/prepareCallHierarchy", { "textDocument" => td(ctrl), "position" => { "line" => l, "character" => c + 5 } })
    inc = timed("callHierarchy/incomingCalls", { "item" => items[0] })
    assert_equal %w[PostsController#create PostsController#update], inc.map { |x| x["from"]["name"] }.sort
    # formatting: trailing spaces and tabs
    fmt = "app/models/comment.rb"
    ftext = File.read(File.join(APP, fmt))
    open(fmt, ftext.sub("  belongs_to :post", "\tbelongs_to :post   "))
    ed = timed("textDocument/formatting", { "textDocument" => td(fmt), "options" => { "tabSize" => 2, "insertSpaces" => true } })
    assert_equal ftext, ed[0]["newText"]
    change(fmt, ftext, 2)
    # inlay hints answer (Spinel's types arrive after a save)
    assert_kind_of Array, timed("textDocument/inlayHint", { "textDocument" => td(ctrl), "range" => { "start" => { "line" => 0, "character" => 0 }, "end" => { "line" => 40, "character" => 0 } } })
  end
end

