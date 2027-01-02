# Jbuilder templates: each template here is compiled by rusp build's
# compiler (cli/jbuilder.rb) and run on Rusp::Jbuilder
# (lib/rusp/view/jbuilder.rb), and rendered by the jbuilder gem (its
# template handler); the two JSON documents must be the same. The gem is only
# the reference: without jbuilder and actionview installed the
# comparisons are skipped (the compiler's refusals are still checked).
# CRuby runs both sides; test/convert_feature_test.rb checks the compiled
# templates in a built app.
#
#   ruby test/jbuilder_test.rb
require "minitest/autorun"
require "json"
require "tmpdir"
require "fileutils"
require "time"

ROOT = File.expand_path("..", __dir__)

begin
  require "action_view"
  require "active_support/json" # (the encoder the gem is used with: times in ISO 8601)
  require "jbuilder"
  require "jbuilder/jbuilder_template"
  ActionView::Template.register_template_handler :jbuilder, JbuilderHandler
  GEM = true
rescue LoadError
  GEM = false
end

# The compiler, with the build's helpers it calls.
module RuspCLI
  RUSP_HOME = ROOT
  $jb_root = ""
  def self.app_glob(pattern) = Dir.glob(File.join($jb_root, pattern))
  def self.app_rel(f) = f.delete_prefix(File.join($jb_root, "app") + "/")
  def self.migration_files = Dir.glob(File.join($jb_root, "db/migrate/*.rb"))
  def self.method_suffix(name) = name.gsub(/[^a-zA-Z0-9]/, "_")
  def self.gen_strip_comment(line) = line.sub(/\s+#[^"'{}]*\z/, "")
  def self.die(msg) = raise(ArgumentError, msg)
end
require File.join(ROOT, "cli/jbuilder")
module Rusp
  class Controller; end
end
require File.join(ROOT, "lib/rusp/view/jbuilder")

# Plain objects with readers, as records are to a template.
NoteRow = Struct.new(:id, :title, :body, :created_at, :draft, :tags, keyword_init: true)
PersonRow = Struct.new(:name, :email, keyword_init: true)

class JbuilderTest < Minitest::Test
  TEMPLATES = {
    "notes/_note" => <<~JB,
      json.extract! note, :id, :title, :created_at
      json.words note.body.to_s.split.size
      json.meta do
        json.draft note.draft
      end
      json.empty_block do
      end
      json.url "https://example.com/notes/\#{note.id}.json"
    JB
    "notes/index" => "json.array! @notes, partial: \"notes/note\", as: :note\n",
    "notes/show" => "json.partial! \"notes/note\", note: @note\n",
    "notes/brief" => "json.array! @notes, :id, :title\n",
    "notes/object" => "json.partial! partial: \"notes/note\", locals: { note: @note }\n",
    "notes/collection" => "json.partial! \"notes/note\", collection: @notes, as: :note\n",
    "notes/tree" => <<~JB,
      json.title @note.title
      json.author @author, :name, :email
      json.nobody nil, partial: "people/person", as: :person
      json.owner @author, partial: "people/person", as: :person
      json.people @people, partial: "people/person", as: :person
      json.tags @note.tags do |tag|
        json.name tag
        json.upper tag.upcase if tag.start_with?("r")
      end
      json.skipped @note.tags do |tag|
        json.name tag if tag == "none"
      end
      json.set! :dynamic_key, 42
      json.set! "block_key" do
        json.inner true
      end
      json.numbers [1, 2, 3]
      json.hash_value a: 1, b: "two"
      json.nothing nil
      json.merge!({ "merged" => { "a" => 1 } })
      json.merge!({ "merged" => { "b" => 2 } })
      json.at Time.utc(2025, 1, 2, 3, 4, 5)
    JB
    "people/_person" => "json.name person.name\njson.email person.email unless person.email.nil?\n",
    "notes/values" => "json.array! [1, \"two\", nil]\n",
    "notes/empty" => "json.array! @none do |n|\n  json.id n.id\nend\n",
    "notes/null" => "json.nil!\n",
    "notes/nothing" => "",
    "notes/children" => "json.child! do\n  json.a 1\nend\njson.child! do\n  json.b 2\nend\n",
    "notes/camel" => "json.key_format! camelize: :lower\njson.first_name \"Ann\"\njson.last_login_at nil\n",
    "notes/ignore" => "json.ignore_nil!\njson.a nil\njson.b 1\n",
    "notes/as_item" => "json.array! @notes, partial: \"notes/item\", as: :item\n",
    "notes/_item" => "json.(item, :id, :title)\n",
    "notes/cached" => "json.cache! [\"v1\", @note.id], expires_in: 600 do\n  json.title @note.title\nend\n"
  }.freeze

  def assigns
    t = Time.utc(2025, 1, 1, 12, 0, 0)
    n1 = NoteRow.new(id: 1, title: "Welcome", body: "Your first note.", created_at: t, draft: false, tags: %w[ruby none rails])
    n2 = NoteRow.new(id: 2, title: "Second", body: "", created_at: t, draft: true, tags: [])
    ann = PersonRow.new(name: "Ann", email: "ann@example.com")
    bob = PersonRow.new(name: "Bob", email: nil)
    { notes: [n1, n2], note: n1, author: ann, people: [ann, bob], none: [] }
  end

  def setup
    @dir = Dir.mktmpdir("rusp-jbuilder")
    $jb_root = @dir
    TEMPLATES.each do |name, src|
      f = File.join(@dir, "app/views", File.dirname(name), File.basename(name) + ".json.jbuilder")
      FileUtils.mkdir_p(File.dirname(f))
      File.write(f, src)
    end
    # the compiled templates, and a method giving them the controller's assigns
    code = RuspCLI.compile_jbuilder_views.sub(/\Arequire_relative .*\n/, "")
    code << "class Rusp::Controller\n  def jb_assign(a)\n" << assigns.keys.map { |k| "    @#{k} = a[:#{k}]\n" }.join << "  end\nend\n"
    File.write(File.join(@dir, "views.rb"), code)
    load File.join(@dir, "views.rb")
    @ctl = Rusp::Controller.new
    @ctl.jb_assign(assigns)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def gem_render(name)
    view = ActionView::Base.with_empty_template_cache.with_view_paths([File.join(@dir, "app/views")], assigns)
    view.define_singleton_method(:controller) { Struct.new(:perform_caching).new(false) } # (json.cache! asks it)
    view.render(template: name, formats: [:json], handlers: [:jbuilder])
  end

  # Every template: the gem's text, key order included.
  def test_every_template_renders_as_the_gem_does
    views = TEMPLATES.keys.reject { |n| File.basename(n).start_with?("_") }
    ours = views.to_h { |n| [n, @ctl.rusp_jbuilder_render(n)] }
    skip "the jbuilder gem is not installed (ours: #{ours.inspect})" unless GEM
    diffs = views.reject { |n| gem_render(n) == ours[n] }.map { |n| "#{n}:\n  gem:  #{gem_render(n)}\n  rusp: #{ours[n]}" }
    assert_empty diffs, diffs.join("\n")
  end

  def test_dispatch
    assert @ctl.rusp_jbuilder?("notes/index")
    refute @ctl.rusp_jbuilder?("notes/_note")
    refute @ctl.rusp_jbuilder?("notes/missing")
  end

  def compile_line(line, partials = ["notes/note"])
    $jb_wanted = {}
    RuspCLI.jbuilder_line(line, "notes", partials)
  end

  def test_lines
    assert_equal "json.set!(\"url\", note_url(note, format: :json))", compile_line("json.url note_url(note, format: :json)")
    assert_equal "  json.set_block!(\"meta\") do", compile_line("  json.meta do")
    assert_equal "json.set_array!(\"tags\", note.tags) do |t|", compile_line("json.tags note.tags do |t|")
    assert_equal "json.array!(@notes) { |__x| __jp_notes_note(json, __x) }", compile_line("json.array! @notes, partial: 'note', as: :note")
    assert_equal "if x", compile_line("if x")
    assert_equal "", compile_line("json.bare")
  end

  def test_refusals
    e = assert_raises(ArgumentError) { compile_line("json.partial! \"notes/missing\", note: @note") }
    assert_match "no partial notes/missing", e.message
    e = assert_raises(ArgumentError) { compile_line("json.partial! \"notes/note\", note: @note, full: true") }
    assert_match "takes one local", e.message
  end
end
