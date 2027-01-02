# Names an app computes at run time (cli/runtime_names.rb), end to end:
# `constantize`, `safe_constantize` and `Object.const_get` of a String, a
# `public_send`/`send` whose name is computed, and `to_sym` of a run-time
# String compile as tables of the names the program has, generated into
# tmp/rusp/runtime_names.rb, with the app file compiled from a line-for-line
# rewrite. An unknown name raises as Ruby would (NameError,
# NoMethodError; ArgumentError from to_sym for a Symbol the program never
# spells). A model's attributes answer a computed send by name, with
# `<column>_before_type_cast`, and the data layer's check no longer
# refuses these shapes in app/.
#
#   RUSP_TEST_PORT=12600 ruby test/runtime_names_feature_test.rb
require "minitest/autorun"
require "net/http"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
PORT = (ENV["RUSP_TEST_PORT"] || "12600").to_i + 7
WORK = Dir.mktmpdir("rusp-rtnames")
APP = File.join(WORK, "rtapp")
Minitest.after_run { FileUtils.rm_rf(WORK) }

def rusp(*args, env: {}, dir: APP)
  Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }.merge(env), RUSP, *args, chdir: dir)
end

class RuntimeNamesTest < Minitest::Test
  def setup
    skip "bin/rusp is not built (cli/build.sh)" unless File.executable?(RUSP)
    return if File.exist?(File.join(APP, "bin/rtapp"))
    out, st = rusp("new", "rtapp", dir: WORK)
    raise "rusp new failed:\n#{out}" unless st.success?
    File.write(File.join(APP, "config/routes.rb"), <<~RUBY)
      Rusp.routes do
        get "/const/:name", to: "names#const"
        get "/safe/:name", to: "names#safe"
        get "/call/:m", to: "names#call"
        get "/sym/:s", to: "names#sym"
        get "/attr/:field", to: "names#attr"
        get "/ivar/:n", to: "names#ivar"
      end
    RUBY
    File.write(File.join(APP, "app/models/widget.rb"), <<~RUBY)
      class Widget < ApplicationRecord
        def label
          "widget \#{name}"
        end

        def raw(field)
          public_send("\#{field}_before_type_cast")
        end
      end
    RUBY
    FileUtils.mkdir_p(File.join(APP, "db/migrate"))
    File.write(File.join(APP, "db/migrate/20260101000000_create_widgets.rb"), <<~RUBY)
      class CreateWidgets < ActiveRecord::Migration[8.1]
        def change
          create_table :widgets do |t|
            t.string :name
            t.integer :size
          end
        end
      end
    RUBY
    File.write(File.join(APP, "app/models/greeter.rb"), <<~RUBY)
      class Greeter
        def self.kind
          "greeter"
        end

        def hello
          "hello"
        end

        def bye
          "bye"
        end
      end
    RUBY
    File.write(File.join(APP, "app/controllers/names_controller.rb"), <<~RUBY)
      class NamesController < ApplicationController
        def const
          render plain: Object.const_get(params[:name]).kind
        rescue NameError
          render plain: "no such class", status: 404
        end

        def safe
          k = params[:name].to_s.safe_constantize
          render plain: k.nil? ? "nil" : k.name
        end

        def call
          render plain: "Greeter".constantize.new.public_send(params[:m])
        rescue NoMethodError
          render plain: "no such method", status: 404
        end

        def sym
          s = params[:s].to_s.to_sym
          render plain: s == :hello ? "the hello symbol" : s.inspect
        rescue ArgumentError
          render plain: "unknown symbol", status: 404
        end

        def ivar
          @known = "known"
          instance_variable_set(:"@\#{params[:n]}", "set")
          render plain: "\#{instance_variable_get(:"@\#{params[:n]}")} \#{instance_variable_get(:"@other").inspect} \#{instance_variable_get(:"@known")}"
        end

        def attr
          w = Widget.create!(name: "w1", size: 3)
          render plain: "\#{w.raw(params[:field])} \#{w.public_send(params[:field])} \#{w.label}"
        end
      end
    RUBY
  end

  def test_runtime_names_compile_as_tables_and_answer_like_ruby
    out, st = rusp("build")
    assert st.success?, out
    refute_match "runtime metaprogramming", out
    names = File.read(File.join(APP, "tmp/rusp/runtime_names.rb"))
    assert_match "def self.rusp_const_lookup(name)", names
    assert_match "when \"Greeter\" then Greeter", names
    assert_match "def rusp_to_sym", names
    assert_match "when \"hello\" then :hello", names
    ctrl = File.read(File.join(APP, "tmp/rusp/controllers/names_controller.rb"))
    assert_match "Rusp.rusp_const_lookup(params[:name])", ctrl
    assert_match ".rusp_safe_constantize", ctrl
    assert_match ".rusp_to_sym", ctrl
    assert_match(/\.rusp_dyn_\d+\(params\[:m\]\)/, ctrl)
    assert_equal File.read(File.join(APP, "app/controllers/names_controller.rb")).lines.size, ctrl.lines.size
    model = File.read(File.join(APP, "tmp/rusp/models/widget.rb"))
    assert_match(/rusp_dyn_\d+\("\#\{field\}_before_type_cast"\)/, model)

    rusp("db:migrate", env: { "RUSP_ENV" => "production" })
    pid = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "0" }, File.join(APP, "bin/rtapp"), chdir: APP, out: File::NULL, err: File::NULL)
    begin
      40.times do
        break if (Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/up")) rescue nil)
        sleep 0.25
      end
      get = ->(path) { r = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}#{path}")); [r.code, r.body] }
      assert_equal ["200", "greeter"], get.("/const/Greeter")
      assert_equal ["404", "no such class"], get.("/const/Nope")
      assert_equal ["200", "Greeter"], get.("/safe/Greeter")
      assert_equal ["200", "nil"], get.("/safe/Nope")
      assert_equal ["200", "bye"], get.("/call/bye")
      assert_equal ["404", "no such method"], get.("/call/nope")
      assert_equal ["200", "the hello symbol"], get.("/sym/hello")
      assert_equal ["404", "unknown symbol"], get.("/sym/never_spelled_anywhere")
      assert_equal ["200", "w1 w1 widget w1"], get.("/attr/name")
      # an instance variable by a computed name
      assert_equal ["200", "set nil known"], get.("/ivar/user")
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end
end
