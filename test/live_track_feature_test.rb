# Live views' change tracking at build time (cli/live.rb, LiveTrack): what
# each template part reads, what each handler may change, and which parts
# are always evaluated. No build: the analysis runs on sources in a
# temporary directory. test/views_feature_test.rb (LiveParityTest) checks
# the compiled result over the socket and in a browser.
#
#   ruby test/live_track_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"
# the whole CLI (the template compiler calls into it); its main runs as
# `rusp --version`, quietly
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

class LiveTrackTest < Minitest::Test
  def track(src, app_defs = [])
    dir = Dir.mktmpdir("rusp-live-track")
    file = File.join(dir, "view_live.rb")
    File.write(file, src)
    RuspCLI::LiveTrack.for_class("ViewLive", [["ViewLive", "Rusp::Live", [], file]], app_defs)
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  VIEW = <<~RUBY
    class ViewLive < Rusp::Live
      attr_reader :title

      def mount(params)
        @count = 0
        @rows = []
        @selected = nil
        @title = "x"
        @user = nil
      end

      def inc
        @count += 1
      end

      def bump(params)
        row = @rows[params[:i].to_i]
        row.n += 1
      end

      def pick(params)
        @selected = @rows[params[:i].to_i]
      end

      def rename(params)
        @selected.name = params[:name]
      end

      def later
        me = self
        Rusp.spawn { me.send_info({}) }
      end

      def add(params)
        stream_insert :items, params
      end

      def save
        persist_everything
      end

      def label
        "\#{@title}: \#{@count}"
      end
    end
  RUBY

  def mask(t, *vars)
    vars.sum { |v| 1 << t.bits.fetch(v) }
  end

  def test_what_template_parts_read
    t = track(VIEW)
    assert_equal ["count"], t.reads("@count", {})
    assert_equal ["user"], t.reads("@user.name.upcase", {})
    assert_equal ["n"], t.reads("t(\"items\", count: @n)", {})
    assert_equal ["rows"], t.reads("@rows.each do |r|\nr.n\nend", {})
    assert_equal ["title", "count"].sort, t.reads("label", {}).sort, "through the view's own method"
    assert_equal ["title"], t.reads("title", {}), "an attr_reader"
    assert_equal ["rows"], t.reads("total", { "total" => ["rows"] }), "a template local"
    assert_equal [], t.reads("Rusp::JS.toggle(to: \"#menu\")", {}), "pure: rendered once"
    assert_equal ["x"], t.reads("form_with(model: @x) do |f|\nf.text_field :name\nend", {})
    assert_nil t.reads("render \"row\", row: @row", {}), "a partial may read anything"
    assert_nil t.reads("live_component Card, id: 1", {})
    assert_nil t.reads("Time.now", {}), "a constant"
    assert_nil t.reads("$counter", {}), "a global"
    assert_nil t.reads("current_user.name", {}), "a helper not known to be pure"
    assert_nil t.reads("total", { "total" => nil }), "a local that cannot be told"
    assert_nil t.reads("@x +", {}), "code that does not parse"
  end

  def test_what_handlers_may_change
    t = track(VIEW, ["persist_everything"])
    %w[count rows selected title user streams].each { |v| t.mask([v]) }
    assert_equal mask(t, "count"), t.write_mask("inc")
    assert_equal mask(t, "rows", "selected"), t.write_mask("bump"), "a change in place through a read (and what may share its objects)"
    assert_equal mask(t, "rows", "selected"), t.write_mask("rename"), "@selected = @rows[i] ties the two"
    assert_equal RuspCLI::LiveTrack::ALL, t.write_mask("later"), "self passed along"
    assert_equal RuspCLI::LiveTrack::ALL, t.write_mask("save"), "a method another file of the app defines"
    assert_equal mask(t, "streams"), t.write_mask("add")
    assert_equal 0, t.write_mask("handle_info"), "not defined: nothing"
  end

  def test_numbers_share_no_object
    t = track(<<~RUBY)
      class ViewLive < Rusp::Live
        def mount(params)
          @laps = []
          @ticks = 0
        end

        def update_assigns(assigns)
          @ticks = assigns[:ticks].to_i
        end

        def lap
          @laps << @ticks
        end
      end
    RUBY
    t.mask(["laps"])
    t.mask(["ticks"])
    assert_equal mask(t, "ticks"), t.write_mask("update_assigns"), "@ticks only ever holds numbers: @laps << @ticks ties nothing"
    assert_equal mask(t, "laps", "ticks"), t.write_mask("lap")
  end

  def test_generated_gates
    t = track(VIEW)
    code = RuspCLI.compile_live_diff("<p><%= @count %></p><% @rows.each do |r| %><i><%= r.n %></i><% end %><%= render \"x\" %>", "v.html.erb", "live.v", t)
    assert_includes code, "__dm = @rusp_dirty.to_i"
    assert_match(/if !__d\.kept\? \|\| \(__dm & #{1 << t.bits["rows"]}\) != 0\n    __d\.open_comp/, code, "the loop is evaluated only when @rows is dirty")
    assert_match(/__d\.slot\(2, __s\)\n    __d\.close_root/, code, "the partial's slot is always evaluated")
    assert_includes code, "@rusp_dirty = 0"
  end

  # A loop of slots alone evaluates its values first and keeps an item
  # whose values are unchanged; one with a branch inside renders as before.
  def test_loop_items_kept_by_their_values
    code = RuspCLI.compile_live_diff("<% @rows.each do |r| %><i id=\"<%= r.id %>\"><%= r.n %></i><% end %>", "v.html.erb", "live.v", nil)
    assert_match(/__d\.item_begin\n    (__m\d+_0) = \(r\.id\)\n    __d\.memo\(\1\)\n    (__m\d+_1) = \(r\.n\)\n    __d\.memo\(\2\)\n    unless __d\.item_kept\?\n/, code)
    assert_match(/Rusp\.out_into\(__o, __m\d+_1\)\n    __d\.slot\(1, __s\)\n    __d\.item_end\n    end\n    end\n    __d\.close_comp/, code)
    code = RuspCLI.compile_live_diff("<% @rows.each do |r| %><i><%= r.n %><% if r.on %>on<% end %></i><% end %>", "v.html.erb", "live.v", nil)
    refute_includes code, "__d.memo("
    assert_match(/__d\.slot\(1, __s\)\n    __d\.item_end\n    end\n    __d\.close_comp/, code)
  end

  # The view's flash is tracked as a variable: put_flash, clear_flash and
  # flash[...] = change it; flash, notice and alert read it; lv:clear-flash
  # marks it (rusp_mark(4)).
  def test_flash_is_tracked
    t = track(<<~RUBY)
      class ViewLive < Rusp::Live
        def mount(params)
          @count = 0
        end

        def save
          put_flash :notice, "Saved"
        end

        def wipe
          clear_flash
        end

        def inc
          @count += 1
        end
      end
    RUBY
    assert_equal ["flash"], t.reads("flash[:notice]", {})
    assert_equal ["flash"], t.reads("notice", {})
    t.mask(["count"])
    t.mask(["flash"])
    assert_equal mask(t, "flash"), t.write_mask("save")
    assert_equal mask(t, "flash"), t.write_mask("wipe")
    assert_equal mask(t, "count"), t.write_mask("inc"), "an event that leaves the flash alone does not render it"
    assert_includes RuspCLI.live_mark_method(t), ": #{1 << t.bits["flash"]})"
  end

  # Colocated hooks: the scripts leave the template, dotted names are
  # scoped to it, and rusp.js gets them ahead of the client.
  def test_colocated_hooks
    src = <<~ERB
      <div id="chart" rusp-hook=".Chart"></div>
      <script type="rusp/hook" name=".Chart">
        export default { mounted() { this.el.textContent = "drawn" } }
      </script>
      <p rusp-hook="Shared"></p>
      <script type="rusp/hook" name="Shared">export default { updated() {} }</script>
    ERB
    hooks = []
    out = RuspCLI.live_strip_hooks(src, "app/live/admin/stats_live.html.erb", hooks)
    assert_equal "<div id=\"chart\" rusp-hook=\"Admin::StatsLive.Chart\"></div>\n<p rusp-hook=\"Shared\"></p>\n", out
    assert_equal ["Admin::StatsLive.Chart", "Shared"], hooks.map(&:first)
    Dir.mktmpdir("rusp-hooks") do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("app/live/admin")
        File.write("app/live/admin/stats_live.html.erb", src)
        js = RuspCLI.live_hooks_js
        assert_includes js, 'H["Admin::StatsLive.Chart"] = (function () {'
        assert_includes js, "return { mounted() { this.el.textContent = \"drawn\" } }"
        refute_includes js, "export default"
      end
    end
    assert_equal "<p>no hooks</p>", RuspCLI.live_strip_hooks("<p>no hooks</p>", "app/live/x_live.html.erb", hooks)
  end
end
