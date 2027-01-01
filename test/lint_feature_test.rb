# rusp lint (gems/rusp_linter): each rule on a snippet it must flag and one
# it must not; `# rusp:disable`; --fix; --json and the exit status; and the
# development gems' commands with and without their Gemfile line (rusp lint,
# rusp console, rusp server's reload note). No build: the rules run in
# process, the commands stop before compiling.
#
#   ruby test/lint_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "json"
require "timeout"
require_relative "../gems/rusp_linter/rules"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
LINT = File.join(ROOT, "gems/rusp_linter/lint.rb")
WORK = Dir.mktmpdir("rusp-lint")
Minitest.after_run { FileUtils.rm_rf(WORK) }

class LintTest < Minitest::Test
  # rule => [[file, code it flags], [file, code it leaves alone]]
  CASES = {
    "spinel/send" => [["app/models/a.rb", "x.send(name)\n"], ["app/models/a.rb", "x.send(:save)\nmailer.deliver(\"send it\")\n"]],
    "spinel/define-method" => [["app/models/a.rb", "define_method(\"\#{n}_label\") { n }\n"], ["app/models/a.rb", "define_method(:label) { 1 }\n"]],
    "spinel/eval" => [["app/models/a.rb", "class_eval(\"def x; end\")\n"], ["app/models/a.rb", "instance_eval { 1 }\nrecord.evaluate(1)\n"]],
    "spinel/method-missing" => [["app/models/a.rb", "def method_missing(n, *a)\nend\n"], ["app/models/a.rb", "def missing_method\nend\n"]],
    "spinel/ivar-reflection" => [["app/models/a.rb", "instance_variable_get(\"@\#{k}\")\n"], ["app/models/a.rb", "instance_variable_get(:@title)\n"]],
    "spinel/class-new" => [["app/models/a.rb", "k = Class.new(base)\n"], ["app/models/a.rb", "k = Class.new(StandardError)\n"]],
    "spinel/object-space" => [["app/models/a.rb", "ObjectSpace.each_object(Class)\n"], ["app/models/a.rb", "Space.each_object\n"]],
    "spinel/const-get" => [["app/models/a.rb", "Object.const_get(params[:type])\nname.constantize\n"], ["app/models/a.rb", "Object.const_get(:Note)\n"]],
    "spinel/fiber" => [["app/models/a.rb", "f = Fiber.new { 1 }\n"], ["app/models/a.rb", "e = Enumerator.new { |y| y << 1 }\n"]],
    "spinel/threads" => [["app/models/a.rb", "Thread.new { work }\n"], ["app/models/a.rb", "ThreadSummary.new\n"]],
    "names/query-method" => [["app/models/report.rb", "class Report\n  def group\n  end\nend\n"],
                             ["app/models/report.rb", "class Report\n  def count\n  end\n\n  private\n\n  def group\n  end\nend\n"]],
    "names/common" => [["app/models/thing.rb", "class Thing\n  attr_reader :kind\nend\n"], ["app/models/thing.rb", "class Thing\n  attr_reader :thing_kind\nend\n"]],
    "security/sql-interpolation" => [["app/models/a.rb", "Note.where(\"title = '\#{params[:t]}'\")\n"], ["app/models/a.rb", "Note.where(\"title = ?\", params[:t])\n"]],
    "security/html-safe" => [["app/views/a/b.html.erb", "<%= params[:q].html_safe %>\n<%= raw params[:q] %>\n"], ["app/views/a/b.html.erb", "<%= params[:q] %>\n<%= t(\"x\").html_safe %>\n"]],
    "security/open-redirect" => [["app/controllers/a.rb", "redirect_to params[:to], allow_other_host: true\n"], ["app/controllers/a.rb", "redirect_to params[:to]\n"]],
    "security/mass-assignment" => [["app/controllers/a.rb", "Note.create(params[:note])\nNote.new(params.permit!)\n"], ["app/controllers/a.rb", "Note.create(params.require(:note).permit(:title))\n"]],
    "rusp/rails-command" => [["bin/setup", "bin/rails db:prepare\nbundle exec rake db:migrate\n"], ["bin/setup", "bin/rusp db:prepare\necho 'rails are made of steel'\n"]],
    "rusp/ignored-file" => [["config/puma.rb", "port 3000\n"], ["config/app.rb", "Rusp.configure { }\n"]]
  }.freeze

  def app(files)
    dir = Dir.mktmpdir("app", WORK)
    files.each do |rel, src|
      FileUtils.mkdir_p(File.join(dir, File.dirname(rel)))
      File.write(File.join(dir, rel), src)
    end
    dir
  end

  def rules(files)
    RuspLint.lint(app(files)).map(&:rule)
  end

  def test_each_rule_flags_its_snippet_and_not_the_other
    assert_equal RuspLint::RULES.keys.sort, CASES.keys.sort, "every rule has a positive and a negative case"
    CASES.each do |rule, (bad, good)|
      assert_includes rules([bad]), rule, "#{rule} should flag #{bad[1].inspect}"
      refute_includes rules([good]), rule, "#{rule} should not flag #{good[1].inspect}"
    end
  end

  def test_findings_say_file_line_rule_and_the_fix
    f = RuspLint.lint(app([["app/models/a.rb", "# a model\n\nx.public_send(name)\n"]])).first
    assert_equal ["app/models/a.rb", 3, "spinel/send", "error"], [f.file, f.line, f.rule, f.severity]
    assert_match "public_send: a call by computed name", f.message
    assert_match "dispatch with a case", f.message
  end

  def test_comments_and_heredocs_are_not_code
    assert_empty rules([["app/models/a.rb", "# x.send(name) would not compile\nsql = <<~SQL\n  eval(x)\nSQL\n"]])
  end

  def test_disable_comments
    assert_empty rules([["app/models/a.rb", "x.send(name) # rusp:disable spinel/send\n"]])
    assert_empty rules([["app/models/a.rb", "x.send(name); ObjectSpace.count # rusp:disable spinel/send, spinel/object-space\n"]])
    assert_empty rules([["app/models/a.rb", "x.send(name) # rusp:disable all\n"]])
    assert_equal ["spinel/send"], rules([["app/models/a.rb", "x.send(name) # rusp:disable spinel/eval\n"]])
    assert_empty rules([["app/views/a/b.html.erb", "<%= raw params[:q] %> <%# rusp:disable security/html-safe %>\n"]])
  end

  def test_fix_rewrites_commands_only
    dir = app([["db/migrate/20260101000000_a.rb", "class A < ActiveRecord::Migration[7.1]\nend\n"],
               ["bin/setup", "#!/bin/sh\nbin/rails db:prepare\nbundle exec rails server\nrake db:seed\n"],
               ["README.md", "Run `bin/rails test`. Rails is a word here. rails new keeps\n"],
               ["app/models/a.rb", "x.send(name)\n"]])
    out, st = Open3.capture2e("ruby", LINT, "--fix", chdir: dir)
    assert_equal 1, st.exitstatus, out # spinel/send is an error --fix leaves to you
    assert_match "fixed  README.md", out
    assert_match "fixed  bin/setup", out
    # a Migration[x.y] tag is kept (Rusp accepts it)
    refute_match "db/migrate", out
    assert_equal "class A < ActiveRecord::Migration[7.1]\nend\n", File.read(File.join(dir, "db/migrate/20260101000000_a.rb"))
    assert_equal "#!/bin/sh\nbin/rusp db:prepare\nrusp server\nrusp db:seed\n", File.read(File.join(dir, "bin/setup"))
    assert_equal "Run `bin/rusp test`. Rails is a word here. rusp new keeps\n", File.read(File.join(dir, "README.md"))
    assert_equal "x.send(name)\n", File.read(File.join(dir, "app/models/a.rb"))
    out, = Open3.capture2e("ruby", LINT, chdir: dir)
    refute_match(/rails-command|db\/migrate/, out)
  end

  def test_json_exit_status_and_paths
    dir = app([["app/models/a.rb", "x.send(name)\n"], ["app/models/b.rb", "class B\n  def label\n  end\nend\n"]])
    out, st = Open3.capture2e("ruby", LINT, "--json", chdir: dir)
    assert_equal 1, st.exitstatus
    data = JSON.parse(out)
    assert_equal [["app/models/a.rb", 1, "spinel/send", "error"], ["app/models/b.rb", 2, "names/common", "warning"]],
                 data["findings"].map { |f| [f["file"], f["line"], f["rule"], f["severity"]] }
    out, st = Open3.capture2e("ruby", LINT, "app/models/b.rb", chdir: dir)
    assert_equal 0, st.exitstatus, out # warnings only
    assert_match "app/models/b.rb:2: names/common: `label`: ", out
    assert_match "rusp lint: 0 errors, 1 warning", out
  end

  # In an app, the language server's checks too: `Blog.ne` (a typo for
  # Blog.new) is an error with its suggestion, before any request reaches it.
  def test_the_language_servers_checks_in_an_app
    dir = app([["config/routes.rb", "Rusp.routes do\n  resources :blogs, only: [:new]\nend\n"],
               ["db/schema.rb", "ActiveRecord::Schema[8.1].define(version: 1) do\n  create_table \"blogs\" do |t|\n    t.string \"title\"\n  end\nend\n"],
               ["app/models/application_record.rb", "class ApplicationRecord < Rusp::Record\nend\n"],
               ["app/models/blog.rb", "class Blog < ApplicationRecord\nend\n"],
               ["app/controllers/application_controller.rb", "class ApplicationController < Rusp::Controller\nend\n"],
               ["app/controllers/blogs_controller.rb", "class BlogsController < ApplicationController\n  def new\n    @blog = Blog.ne\n    Blgo.count # rusp:disable rusp/undefined-constant\n  end\nend\n"],
               ["app/views/blogs/new.html.erb", "<h1>New</h1>\n"]])
    found = RuspLint.lint(dir)
    f = found.find { |x| x.rule == "rusp/undefined-method" }
    assert f, found.inspect
    assert_equal ["app/controllers/blogs_controller.rb", 3, "error"], [f.file, f.line, f.severity]
    assert_match "undefined method 'ne' for class Blog (a model); did you mean 'new'?", f.message
    assert_nil found.find { |x| x.rule == "rusp/undefined-constant" }, "rusp:disable is honoured"
    out, st = Open3.capture2e("ruby", LINT, chdir: dir)
    assert_equal 1, st.exitstatus
    assert_match "app/controllers/blogs_controller.rb:3: rusp/undefined-method:", out
  end

  def test_fast_on_a_large_app
    big = File.join(ROOT, "examples/campfire")
    skip "examples/campfire is not here" unless Dir.exist?(big)
    # process CPU time, which a loaded machine does not inflate (the language
    # server's index and checks included: about a second of it)
    t = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    RuspLint.lint(big)
    assert_operator Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - t, :<, 5
  end

  # ---- the development gems' commands -----------------------------------------------

  def need_cli
    skip "bin/rusp is not built (SPINEL=... cli/build.sh)" unless File.executable?(RUSP)
    out, = Open3.capture2e(RUSP, "help", "lint")
    skip "bin/rusp predates rusp lint: rebuild it (cli/build.sh)" unless out.include?("rusp lint")
  end

  def rusp_app(gemfile)
    app([["Gemfile", gemfile], ["config/routes.rb", "Rusp.routes do\nend\n"], ["app/models/a.rb", "x.send(name)\n"]])
  end

  DEV = "gem \"rusp_sqlite\"\n\ngroup :development do\n  gem \"rusp_linter\"\n  gem \"rusp_console\"\nend\n"

  def test_lint_and_console_need_their_gem
    need_cli
    env = { "RUSP_SKIP_SPINEL_CHECK" => "1" }
    bare = rusp_app("gem \"rusp_sqlite\"\n")
    out, st = Open3.capture2e(env, RUSP, "lint", chdir: bare)
    refute st.success?
    assert_match "rusp lint is the rusp_linter gem's: add it to the Gemfile's development group", out
    assert_match "gem \"rusp_linter\"", out
    out, st = Open3.capture2e(env, RUSP, "console", chdir: bare)
    refute st.success?
    assert_match "rusp console is the rusp_console gem's: add it to the Gemfile's development group", out
    with = rusp_app(DEV)
    out, st = Open3.capture2e(env, RUSP, "lint", chdir: with)
    assert_equal 1, st.exitstatus, out
    assert_match "app/models/a.rb:1: spinel/send: ", out
  end

  # What rusp new and the generators write lints clean (their migrations
  # carry a Migration[8.1] tag).
  def test_a_new_app_and_its_scaffold_lint_clean
    need_cli
    env = { "RUSP_SKIP_SPINEL_CHECK" => "1" }
    out, st = Open3.capture2e(env, RUSP, "new", "demo", chdir: WORK)
    assert st.success?, out
    dir = File.join(WORK, "demo")
    out, st = Open3.capture2e(env, RUSP, "generate", "scaffold", "Post", "title:string", "body:text", chdir: dir)
    assert st.success?, out
    assert_match "ActiveRecord::Migration[8.1]", File.read(Dir.glob(File.join(dir, "db/migrate/*_create_posts.rb")).first)
    out, st = Open3.capture2e(env, RUSP, "lint", chdir: dir)
    assert st.success?, out
    assert_match "rusp lint: no problems", out
  end
end
