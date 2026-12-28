# The framework's own types hold whatever else the program defines: a class
# of the app (or of a gem, or of a Spinel package such as openssl's BN)
# whose `to_i` returns a value Spinel cannot type does not widen Rusp's
# Integers. Response.code_for answers with literals and KNOWN_CODES, never
# the untyped value given nor `.to_i` of it (whose candidates are every
# class's to_i, under an is_a?(Integer) guard too).
#
#   ruby test/typing_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = Dir.mktmpdir("rusp-typing")
Minitest.after_run { FileUtils.rm_rf(WORK) }

def spinel_path
  cfg = File.join(ROOT, "cli/config.rb")
  return "" unless File.exist?(cfg)
  File.read(cfg)[/^SPINEL = "([^"]*)"/, 1].to_s
end

class TypingTest < Minitest::Test
  def setup
    skip "bin/rusp is not built (cli/build.sh)" unless File.executable?(RUSP)
    skip "Spinel not found" unless File.executable?(spinel_path)
  end

  # KNOWN_CODES are Rusp.status_code's codes, and each has a reason phrase.
  def test_code_for_is_the_status_table
    src = File.read(File.join(ROOT, "lib/rusp/server/response.rb"))
    arms = src[/def self.status_code\(sym\)(.*?)\n  end/m, 1].scan(/^    when :(\w+) then (\d+)$/).map { |k, v| [k, v.to_i] }
    reasons = src[/def self.reason_phrase\(code\)(.*?)\n  end/m, 1].scan(/^    when (\d+) then "/).flatten.map(&:to_i)
    known = src[/KNOWN_CODES = \[([^\]]*)\]/, 1].split(", ").map(&:to_i)
    assert_equal arms.map(&:last).uniq.sort, known
    assert_equal reasons, known
  end

  def test_an_untyped_to_i_elsewhere_leaves_rusps_integers_typed
    File.write(File.join(WORK, "app.rb"), <<~RUBY)
      require_relative #{File.join(ROOT, "lib/rusp").dump}

      # (as OpenSSL::BN keeps its value: read back through instance_variable_get)
      class Big
        def initialize(v)
          @value = v.is_a?(Big) ? (v.instance_variable_get(:@value) || 0) : v
        end

        def to_i = @value || 0
      end

      class PagesController < Rusp::Controller
        def show
          render plain: Big.new(Big.new(params[:n].to_i)).to_i.to_s, status: params[:s] == "1" ? 201 : :ok
        end
      end

      Rusp.routes do
        get "/show", to: "pages#show"
      end

      Rusp.run
    RUBY
    # the generated program only (Spinel is run on it below, with --warn-widen)
    out, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1", "SPINEL" => "/usr/bin/false" }, RUSP, "build", "app.rb", "-o", "build/app", chdir: WORK)
    main = File.join(WORK, "build/app.main.rb")
    assert File.exist?(main), out
    out, = Open3.capture2e(spinel_path, main, "-c", "-o", File.join(WORK, "build/app.c"), "--warn-widen", chdir: WORK)
    refute out.include?("the return of `code_for` widened"), out.lines.grep(/code_for/).first(6).join
    assert_match(/the return of `to_i` widened/, out, "the app's own to_i is untyped (what the test is about)")
  end
end
