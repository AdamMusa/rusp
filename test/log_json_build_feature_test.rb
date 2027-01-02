# JSON request logs formatted in C (lib/rusp/support/log_json.rb) are
# compiled into every release build of an app with a database, so that
# RUSP_LOG_FORMAT=json at run time gets them without the build being told
# (the Ruby lines cost ~100k instructions more per request); an app without
# a database gets them only when asked (RUSP_LOG_FORMAT=json at build time,
# or config.log_format = :json), and so does `rusp server` (Fluxpinel).
# No build: the build hook runs on sources in a temporary directory.
#
#   ruby test/log_json_build_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "stringio"
require "fileutils"
args = ARGV.dup
ARGV.replace(["--version"])
out = $stdout
err = $stderr
$stdout = StringIO.new
$stderr = StringIO.new
begin
  load File.expand_path("../cli/rusp.rb", __dir__)
rescue SystemExit
  nil
ensure
  $stdout = out
  $stderr = err
  ARGV.replace(args)
end

class LogJsonBuildTest < Minitest::Test
  def requires(uses_db, interpreted: false, env: nil, config: nil)
    dir = Dir.mktmpdir("rusp-log-json")
    FileUtils.mkdir_p(File.join(dir, "app/models"))
    FileUtils.mkdir_p(File.join(dir, "config"))
    File.write(File.join(dir, "app/models/post.rb"), "class Post < ApplicationRecord\nend\n") if uses_db
    File.write(File.join(dir, "config/app.rb"), config.to_s)
    was_env = ENV["RUSP_LOG_FORMAT"]
    was_int = $rusp_cli_interpreted
    ENV["RUSP_LOG_FORMAT"] = env
    $rusp_cli_interpreted = interpreted
    m = +""
    Dir.chdir(dir) { RuspCLI.services_requires(m, "/lib", uses_db) }
    m
  ensure
    ENV["RUSP_LOG_FORMAT"] = was_env
    $rusp_cli_interpreted = was_int
    FileUtils.rm_rf(dir) if dir
  end

  def test_a_database_app_formats_json_lines_in_c
    assert_includes requires(true), "rusp/support/log_json"
    assert_equal 1, requires(true, env: "json").scan("rusp/support/log_json").size, "once"
  end

  def test_rusp_server_and_apps_without_a_database_only_when_asked
    refute_includes requires(true, interpreted: true), "rusp/support/log_json"
    refute_includes requires(false), "rusp/support/log_json"
    assert_includes requires(false, env: "json"), "rusp/support/log_json"
    assert_includes requires(false, config: "Rusp.configure { |c| c.log_format = :json }\n"), "rusp/support/log_json"
  end
end
