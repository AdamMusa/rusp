# `rusp convert` on an app tested with RSpec (spec/): its specs become
# tests `rusp test` runs, and its FactoryBot factories Rusp's own
# (Rusp.factory, test/factories/):
#
#   RSpec.describe Plan, type: :model do         class PlanTest < ActiveSupport::TestCase
#     let(:user) { create(:user) }                 def user ... create(:user) (made once per test)
#     before { user.confirm! }                     called first in each test of its group
#     describe "scopes" do
#       it "returns active plans" do               test "scopes returns active plans" do
#         expect(Plan.active).to eq([active])        assert_equal([active], Plan.active)
#       end                                        end
#     end
#   end                                          end
#
# Nested groups (describe / context) are flattened: a test's name is its
# groups' descriptions and its own; the befores and lets of its groups run
# for it, the innermost let of a name winning. Matchers become Minitest
# assertions (eq, be, include, match, change { }.by, raise_error,
# have_http_status, redirect_to, have_attributes, contain_exactly, be_<x>
# predicates, shoulda's validate_presence_of / inclusion / length and
# associations, ...). A test that uses what has no Minitest form here
# (RSpec mocks, shared examples, an unknown matcher) is kept with a `skip`
# naming it, and CONVERSION.md lists it.
#
#   FactoryBot.define do                         Rusp.factory :plan do
#     factory :plan do                             name { |n| "Plan #{n}" }
#       sequence(:name) { |n| "Plan #{n}" }        user
#       user                                     end
#       trait(:pro) { tier { "pro" } }           Rusp.factory :plan_pro, parent: :plan do
#     end                                          tier { "pro" }
#   end                                          end     (create(:plan, :pro) -> create(:plan_pro))

module RuspCLI
  $cv_rspec_skipped = [["", ""]].first(0) # [test file:line, why]
  $cv_rspec_notes = [""].first(0)         # what CONVERSION.md lists under "To check"
  $cv_rspec_traits = [""].first(0)        # factory_trait names made from traits

  # A spec's folder -> the test folder and the test class its tests subclass.
  RSPEC_DIRS = { "models" => "models", "requests" => "integration", "request" => "integration", "controllers" => "controllers",
                 "system" => "system", "features" => "system", "feature" => "system", "mailers" => "mailers", "jobs" => "jobs",
                 "helpers" => "helpers", "services" => "services", "routing" => "integration", "views" => "views", "lib" => "lib" }

  # The helpers the converted tests call (in test/test_helper.rb).
  RSPEC_HELPERS = <<~'RUBY'

    # Assertions for the matchers of the app's RSpec specs (rusp convert).
    module RSpecAssertions
      # contain_exactly / match_array: the same elements, in any order.
      def assert_same_elements(expected, actual, msg = nil)
        rest = actual.to_a.dup
        missing = [] #: Array[untyped]
        expected.each do |e|
          i = rest.index { |a| a == e }
          if i.nil?
            missing << e
          else
            rest.delete_at(i)
          end
        end
        assert(missing.empty? && rest.empty?, msg || "Expected the same elements as #{expected.inspect}, got #{actual.to_a.inspect}")
      end

      # validate_presence_of(:name)
      def assert_validates_presence(record, attr, writer)
        writer.call(record, nil)
        record.valid?
        assert_includes record.errors[attr], "can't be blank", "Expected #{attr} to be required"
      end

      # validate_inclusion_of(:kind).in_array(list)
      def assert_validates_inclusion(record, attr, list, writer)
        list.each do |v|
          writer.call(record, v)
          record.valid?
          assert_empty record.errors[attr], "Expected #{attr} #{v.inspect} to be allowed"
        end
        writer.call(record, "rusp-outside-the-list")
        record.valid?
        refute_empty record.errors[attr], "Expected #{attr} outside #{list.inspect} to be refused"
      end

      # have_many(:posts) / belong_to(:user) / have_one(:profile)
      def assert_association(klass, name, macro)
        a = klass.reflect_on_association(name)
        assert(!a.nil?, "Expected #{klass.name} to have an association #{name}")
        assert_equal macro, a.macro.to_s, "Expected #{klass.name}.#{name} to be #{macro}" unless a.nil?
      end
    end

    class ActiveSupport::TestCase
      include RSpecAssertions
    end
  RUBY

  # ---- the step --------------------------------------------------------------

  # spec/ -> test/: the factories, the support files, the specs, the
  # fixtures. Nothing when the app has no specs.
  #: (String, String) -> void
  def self.convert_rspec(src, dest)
    specs = Dir.glob(File.join(src, "spec/**/*_spec.rb")).sort
    facts = Dir.glob(File.join(src, "spec/factories/**/*.rb")).sort + Dir.glob(File.join(src, "spec/factories.rb"))
    return if specs.empty? && facts.empty?
    facts.each do |f|
      rel = f.delete_prefix(src + "/")
      out = rel == "spec/factories.rb" ? "test/factories/factories.rb" : rel.sub(%r{\Aspec/factories/}, "test/factories/")
      text = convert_rspec_factories(File.read(f), rel)
      mkdir_p(File.dirname(File.join(dest, out)))
      File.write(File.join(dest, out), text)
      $cv_rewritten << [out, "FactoryBot's factories (#{rel}) as Rusp.factory"]
    end
    Dir.glob(File.join(src, "spec/fixtures/**/*")).sort.each do |f|
      next if File.directory?(f)
      out = File.join(dest, "test", f.delete_prefix(File.join(src, "spec") + "/"))
      next if File.exist?(out)
      mkdir_p(File.dirname(out))
      File.write(out, File.binread(f))
      $cv_copied << out.delete_prefix(dest + "/")
    end
    includes = convert_rspec_support(src, dest)
    specs.each do |f|
      rel = f.delete_prefix(src + "/")
      parts = rel.delete_prefix("spec/").split("/")
      dir = parts.size > 1 ? (RSPEC_DIRS[parts[0].to_s] || parts[0].to_s) : ""
      sub = parts.size > 2 ? parts[1..-2].to_a.join("/") + "/" : ""
      base = File.basename(rel, "_spec.rb")
      out = "test/#{dir.empty? ? "" : dir + "/"}#{sub}#{base}_test.rb"
      out = out.sub(/_test\.rb\z/, "_spec_test.rb") if File.exist?(File.join(dest, out))
      type = parts.size > 1 ? parts[0].to_s : ""
      text = convert_rspec_spec(File.read(f), out, type, dest)
      mkdir_p(File.dirname(File.join(dest, out)))
      File.write(File.join(dest, out), text)
      $cv_rewritten << [out, "RSpec's #{rel} as Minitest tests (rusp test)"]
    end
    convert_rspec_helper(dest, includes)
    $cv_rspec_skipped.each { |sk| convert_human(sk[0].to_s, "a converted RSpec test kept with a skip", "#{sk[1]}: port it by hand, then remove its skip") }
    n = $cv_rspec_skipped.size
    $cv_rspec_notes << "#{specs.size} RSpec spec file#{specs.size == 1 ? "" : "s"} became Minitest tests in test/ (`rusp test` runs them)" +
                       (n.zero? ? "" : "; #{n} test#{n == 1 ? " is" : "s are"} kept with a `skip` naming what has no Minitest form here (listed below)")
  end

  # test/test_helper.rb: the assertions the converted matchers call, the
  # modules spec/support's RSpec.configure included, and its files.
  #: (String, Array[String]) -> void
  def self.convert_rspec_helper(dest, includes)
    helper = File.join(dest, "test/test_helper.rb")
    # (rusp new writes none: the helpers go in a new one, which rusp test loads first)
    t = File.exist?(helper) ? File.read(helper) : "# Loaded before the tests (rusp test).\n"
    mkdir_p(File.dirname(helper))
    return if t.include?("module RSpecAssertions")
    add = RSPEC_HELPERS.dup
    supp = Dir.glob(File.join(dest, "test/support/**/*.rb")).sort.map { |f| f.delete_prefix(File.join(dest, "test") + "/").delete_suffix(".rb") }
    unless supp.empty?
      add = "\n" + supp.map { |s| "require_relative #{s.dump}\n" }.join + add
    end
    incl = includes.reject { |m| m.match?(/\A(FactoryBot|Shoulda|Rails\.application\.routes|ActiveSupport::Testing)/) }.uniq
    add << "\nclass ActiveSupport::TestCase\n#{incl.map { |m| "  include #{m}\n" }.join}end\n" unless incl.empty?
    File.write(helper, t.rstrip + "\n" + add)
    $cv_rewritten << ["test/test_helper.rb", "the assertions of the converted RSpec matchers (RSpecAssertions)"]
  end

  # spec/support/*.rb -> test/support/ (without their RSpec.configure
  # blocks); answers the modules those blocks included in the examples.
  #: (String, String) -> Array[String]
  def self.convert_rspec_support(src, dest)
    incl = [""].first(0)
    hooks = [""].first(0)
    files = Dir.glob(File.join(src, "spec/{rails_helper,spec_helper}.rb")) + Dir.glob(File.join(src, "spec/support/**/*.rb")).sort
    files.each do |f|
      rel = f.delete_prefix(src + "/")
      lines = File.read(f).lines
      keep = [""].first(0)
      i = 0
      while i < lines.size
        l = lines[i].to_s
        if l.match?(/\A\s*(RSpec|Shoulda::Matchers)\.configure\b/)
          j = config_statement_end(lines, i)
          (i..j).each do |k|
            s = lines[k].to_s
            if (m = s.match(/\A\s*\w+\.include\s*\(?\s*([A-Z][\w:]*)/))
              incl << m[1].to_s
            elsif s.match?(/\A\s*\w+\.(before|after|around)\b/)
              hooks << "#{rel}:#{k + 1}"
            end
          end
          i = j + 1
          next
        end
        keep << l unless l.match?(/\A\s*require(_relative)?\s+["'](rails_helper|spec_helper|rspec[\w\/]*|factory_bot\w*|shoulda[\w\/-]*|capybara[\w\/]*|\.\.\/config\/environment|support\/\w+)["']/)
        i += 1
      end
      next unless rel.start_with?("spec/support/")
      out = "test/" + rel.delete_prefix("spec/")
      mkdir_p(File.dirname(File.join(dest, out)))
      File.write(File.join(dest, out), keep.join)
      $cv_rewritten << [out, "#{rel} without its RSpec.configure block"]
    end
    unless hooks.empty?
      $cv_rspec_notes << "hooks of RSpec.configure (config.before / after / around) are not carried over: #{hooks.join(", ")}"
    end
    incl
  end

  # ---- factories ---------------------------------------------------------------

  # FactoryBot.define blocks -> Rusp.factory blocks (the lines
  # cli/features.rb parse_factories reads); traits become factories of
  # their own (factory_trait, with the factory as parent), nested factories
  # too; transient attributes, callbacks and the like go to "To check".
  #: (String, String) -> String
  def self.convert_rspec_factories(src, rel)
    lines = src.lines
    facts = [["", "", "", ""]].first(0) # [name, class, parent, its lines]
    stack = [[0, 0]].first(0)            # [index in facts, indentation of its `factory` / `trait` line]
    skipped = [""].first(0)
    i = 0
    while i < lines.size
      line = lines[i].to_s.chomp
      st = line.strip
      ind = line[/\A\s*/].to_s.length
      if st.empty? || st.start_with?("#") || st.match?(/\AFactoryBot\.define\s+do\z/) || st.match?(/\A(require|module|class)\b/)
        i += 1
        next
      end
      if st == "end"
        stack.pop if !stack.empty? && ind == stack[-1][1]
        i += 1
        next
      end
      cur = stack.empty? ? nil : facts[stack[-1][0]]
      if (m = st.match(/\Afactory\s*\(?\s*:(\w+)\s*(,.*?)?\)?\s+do\z/))
        opts = m[2].to_s
        klass = opts[/class:\s*["']?(?:::)?([A-Z][\w:]*)["']?/, 1].to_s
        parent = opts[/parent:\s*:(\w+)/, 1].to_s
        parent = cur[0].to_s if parent.empty? && !cur.nil?
        klass = cur[1].to_s if klass.empty? && !cur.nil? # (a nested factory builds its outer factory's class)
        skipped << "#{rel}:#{i + 1} aliases" if opts.include?("aliases:")
        facts << [m[1].to_s, klass, parent, ""]
        stack << [facts.size - 1, ind]
        i += 1
        next
      end
      j = config_statement_end(lines, i)
      if cur.nil?
        i = j + 1
        next
      end
      if (t = st.match(/\Atrait\s*\(?\s*:(\w+)\s*\)?\s*(do|\{)/))
        # a trait: a factory of its own, whose parent is this one (create(:user, :admin) -> create(:user_admin))
        tname = "#{cur[0]}_#{t[1]}"
        $cv_rspec_traits << tname
        body = [""].first(0)
        convert_rspec_block_body(lines, i, j).each do |b|
          c = convert_rspec_factory_line(b.strip, rel, skipped, i)
          body << "  #{c}\n" unless c.empty?
        end
        facts << [tname, cur[1].to_s, cur[0].to_s, body.join]
        i = j + 1
        next
      end
      if st.match?(/\A(transient|after|before|callback|initialize_with|to_create|skip_create)\b/)
        skipped << "#{rel}:#{i + 1} #{st[/\A\w+/]}"
        i = j + 1
        next
      end
      text = j > i ? (i..j).map { |k| lines[k].to_s.strip }.join("; ").sub(/\{;\s*/, "{ ").sub(/;\s*\}\z/, " }").sub(/\bdo;\s*/, "{ ").sub(/;\s*end\z/, " }") : st
      c = convert_rspec_factory_line(text, rel, skipped, i)
      cur[3] = cur[3].to_s + "  #{c}\n" unless c.empty?
      i = j + 1
    end
    unless skipped.empty?
      $cv_rspec_notes << "factory lines with no Rusp.factory form (transient attributes, callbacks, aliases) were left out: #{skipped.join(", ")}"
    end
    out = +"# FactoryBot's factories of #{rel}, as Rusp's (rusp convert; test/factories, docs/tooling.md).\n"
    facts.each do |f|
      head = "Rusp.factory :#{f[0]}"
      head += ", class: #{f[1].to_s.dump}" unless f[1].to_s.empty?
      head += ", parent: :#{f[2]}" unless f[2].to_s.empty?
      out << head << " do\n" << f[3].to_s << "end\n"
    end
    out
  end

  # The lines inside a block that spans lines[i..j] (its opener and closer left out;
  # a one-line `{ ... }` body as its statements).
  #: (Array[String], Integer, Integer) -> Array[String]
  def self.convert_rspec_block_body(lines, i, j)
    if i == j
      inner = lines[i].to_s[/\{(.*)\}\s*$/, 1] || lines[i].to_s[/\bdo\b(.*)\bend\s*$/, 1]
      return inner.to_s.split(";").map(&:strip).reject(&:empty?)
    end
    ((i + 1)...j).map { |k| lines[k].to_s.rstrip }.reject { |l| l.strip.empty? }
  end

  # One attribute line of a factory as Rusp.factory reads it ("" to leave it out).
  #: (String, String, Array[String], Integer) -> String
  def self.convert_rspec_factory_line(st, rel, skipped, i)
    # sequence(:email) { |n| "u#{n}@x" } -> email { |n| "u#{n}@x" }
    if (s = st.match(/\Asequence\s*\(\s*:(\w+)\s*\)\s*\{\s*(?:\|\s*(\w+)\s*\|)?(.*)\}\z/))
      var = s[2].to_s
      body = s[3].to_s.strip
      body = "#{var} = n; #{body}" unless var.empty? || var == "n"
      return "#{s[1]} { |n| #{body} }"
    end
    return "" if st.match?(/\Asequence\s*\(/) && (skipped << "#{rel}:#{i + 1} sequence")
    # association(:author, factory: :user) / association :user
    if (a = st.match(/\Aassociation\s*\(?\s*:(\w+)\s*(?:,\s*factory:\s*:(\w+))?(.*?)\)?\z/))
      skipped << "#{rel}:#{i + 1} association traits" unless a[3].to_s.strip.empty?
      return "association :#{a[1]}#{a[2].nil? ? "" : ", factory: :#{a[2]}"}"
    end
    # user (an association by the factory's name)
    return st if st.match?(/\A\w+\z/)
    # name { ... } / name "value"
    if (b = st.match(/\A(\w+)\s*\{\s*(?:\|\s*(\w+)\s*\|)?(.*)\}\z/))
      var = b[2].to_s
      body = b[3].to_s.strip
      # association(:user) inside a value: the factory's create method
      body = body.gsub(/\bassociation\s*\(\s*:(\w+)\s*(?:,\s*factory:\s*:(\w+))?[^)]*\)/) { "create_#{$2 || $1}" }
      return "#{b[1]} { #{body} }" if var.empty?
      return "#{b[1]} { |n| #{var == "n" ? "" : "#{var} = n; "}#{body} }"
    end
    return st if st.match?(/\A\w+\s+\S/)
    skipped << "#{rel}:#{i + 1} #{st[0, 40]}"
    ""
  end

  # ---- specs -------------------------------------------------------------------

  # A node of a spec's tree:
  #   kind: group / example / before / after / let / subject / raw / other
  class SpecNode
    attr_accessor :kind, :text, :args, :body, :children, :parent, :line, :bang, :gid

    def initialize(kind, text, args, line)
      @kind = kind
      @text = text
      @args = args
      @body = [""].first(0)
      @children = [] #: Array[RuspCLI::SpecNode]
      @parent = nil
      @line = line
      @bang = false
      @gid = 0
    end
  end

  RSPEC_DSL = /\A(\s*)(RSpec\.)?(describe|context|feature|scenario|it|specify|example|xit|xspecify|xexample|xdescribe|xcontext|fit|fdescribe|fcontext|before|after|around|prepend_before|append_before|let!?|subject!?|shared_examples(?:_for)?|shared_context|it_behaves_like|it_should_behave_like|include_examples|include_context)(?![\w?:=.])(.*)\z/

  # A spec's text -> a test file's.
  #: (String, String, String, String) -> String
  def self.convert_rspec_spec(src, out_rel, type, dest)
    lines = src.lines.map(&:chomp)
    root = SpecNode.new("group", "", "", 0)
    rspec_parse(lines, 0, lines.size - 1, root)
    text = +""
    names = [""].first(0)
    root.children.each do |n|
      if n.kind == "group"
        text << rspec_class(n, out_rel, type, dest, names)
      elsif n.kind == "raw"
        n.body.each do |l|
          text << (l.match?(/\A\s*require\s+["'](rails_helper|spec_helper)["']/) ? "require \"test_helper\"" : l) << "\n"
        end
      else
        text << "# (rusp convert: #{n.text} outside a describe is not carried over)\n"
        $cv_rspec_skipped << ["#{out_rel}", "#{n.text} outside a describe"]
      end
    end
    text = "require \"test_helper\"\n\n" + text unless text.include?("require \"test_helper\"")
    text.gsub(/\n{3,}/, "\n\n")
  end

  # The lines of a block body read into nodes under PARENT.
  #: (Array[String], Integer, Integer, RuspCLI::SpecNode) -> void
  def self.rspec_parse(lines, from, to, parent)
    i = from
    raw = nil
    while i <= to
      line = lines[i].to_s
      m = line.match(RSPEC_DSL)
      if m.nil? || line.strip.start_with?("#")
        if raw.nil?
          raw = SpecNode.new("raw", "", "", i + 1)
          raw.parent = parent
          parent.children << raw
        end
        raw.body << line
        i += 1
        next
      end
      raw = nil
      word = m[3].to_s
      rest = m[4].to_s
      j = rspec_block_end(lines, i)
      hd = rspec_header(rest)
      args = hd[0]
      inline = hd[1]
      kind = case word
             when "describe", "context", "feature", "xdescribe", "xcontext", "fdescribe", "fcontext" then "group"
             when "it", "specify", "example", "scenario", "xit", "xspecify", "xexample", "fit" then "example"
             when "before", "prepend_before", "append_before" then "before"
             when "after" then "after"
             when "let", "let!" then "let"
             when "subject", "subject!" then "subject"
             else "other"
             end
      node = SpecNode.new(kind, word, args, i + 1)
      node.parent = parent
      node.bang = word.end_with?("!") || word.start_with?("x")
      parent.children << node
      if kind == "group"
        rspec_parse(lines, i + 1, j - 1, node) if j > i
      elsif !inline.nil?
        node.body << inline
      elsif j > i
        ((i + 1)...j).each { |k| node.body << lines[k].to_s }
      end
      i = j + 1
    end
  end

  # [args, one-line body or nil] of a DSL line's rest (`(:user) { create(:user) }`,
  # ` "does" do`, ` { should be_valid }`).
  #: (String) -> Array[String?]
  def self.rspec_header(rest)
    r = rest.strip
    if (m = r.match(/\A(.*?)\s*\bdo(\s*\|[^|]*\|)?\s*\z/)) && rspec_balanced?(m[1].to_s)
      return [rspec_unparen(m[1].to_s), nil]
    end
    # a `{ ... }` block: the first `{` at depth 0 that is not a Hash argument's
    depth = 0
    k = 0
    q = ""
    while k < r.length
      ch = r[k].to_s
      if !q.empty?
        k += 1 if ch == "\\"
        q = "" if ch == q
      elsif ch == "\"" || ch == "'"
        q = ch
      elsif ch == "(" || ch == "["
        depth += 1
      elsif ch == ")" || ch == "]"
        depth -= 1
      elsif ch == "{" && depth == 0
        args = r[0, k].to_s
        body = r[k + 1..].to_s
        body = body.sub(/\}\s*\z/, "") if body.rstrip.end_with?("}") && rspec_balanced?(body.sub(/\}\s*\z/, ""))
        body = body.sub(/\A\s*\|[^|]*\|/, "")
        return [rspec_unparen(args), body.strip]
      end
      k += 1
    end
    [rspec_unparen(r), ""]
  end

  #: (String) -> String
  def self.rspec_unparen(s)
    t = s.strip
    t = t[1..-2].to_s.strip if t.start_with?("(") && t.end_with?(")") && rspec_balanced?(t[1..-2].to_s)
    t
  end

  # Are the brackets of S balanced (strings left out)?
  #: (String) -> bool
  def self.rspec_balanced?(s)
    c = s.gsub(/"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'/, "\"\"")
    d = 0
    c.each_char do |ch|
      d += 1 if ch == "(" || ch == "[" || ch == "{"
      d -= 1 if ch == ")" || ch == "]" || ch == "}"
      return false if d < 0
    end
    d == 0
  end

  # How a line changes the block depth (brackets, do ... end, keyword blocks).
  #: (String) -> Integer
  def self.rspec_depth(line)
    code = line.gsub(/"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'/, "\"\"").gsub(%r{/(?:\\.|[^/\\])+/(?=[\s,).]|\z)}, "//")
    code = code.sub(/\s#.*\z/, "").sub(/\A\s*#.*\z/, "")
    d = code.count("([{") - code.count(")]}")
    d += 1 if code.match?(/\bdo(\s*\|[^|]*\|)?\s*\z/)
    d += 1 if code.match?(/\A\s*(if|unless|while|until|case|begin|def|class|module)\b(?![?!:])/) && !code.match?(/\bend\s*\z/) && !code.match?(/\A\s*def\s+[\w.]+[?!]?(\([^()]*\))?\s*=\s*\S/)
    d += 1 if code.match?(/(=|\(|\|\||&&|return)\s*(if|unless|case|begin)\b/) && !code.match?(/\bend\s*\z/)
    d -= 1 if code.match?(/\A\s*end\b/)
    d
  end

  # The last line of the statement or block that starts at lines[i].
  #: (Array[String], Integer) -> Integer
  def self.rspec_block_end(lines, i)
    d = rspec_depth(lines[i].to_s)
    j = i
    heredoc = ""
    while d > 0 && j + 1 < lines.size
      j += 1
      l = lines[j].to_s
      unless heredoc.empty?
        heredoc = "" if l.strip == heredoc
        next
      end
      if (h = l.match(/<<[~-]?(['"]?)([A-Z_]\w*)\1/))
        heredoc = h[2].to_s
      end
      d += rspec_depth(l)
    end
    j
  end

  # ---- a describe as a test class ------------------------------------------------

  # A top-level describe -> `class XTest < Base ... end`.
  #: (RuspCLI::SpecNode, String, String, String, Array[String]) -> String
  def self.rspec_class(top, out_rel, type, dest, names)
    first = rspec_first_arg(top.args)
    const = first.match?(/\A(::)?[A-Z][\w:]*\z/) ? first.delete_prefix("::") : ""
    kind = top.args[/type:\s*:(\w+)/, 1].to_s
    kind = type if kind.empty?
    base = case kind
           when "request", "requests", "controller", "controllers", "routing", "api" then "ActionDispatch::IntegrationTest"
           when "system", "feature", "features"
             File.exist?(File.join(dest, "test/application_system_test_case.rb")) ? "ApplicationSystemTestCase" : "ActionDispatch::SystemTestCase"
           else "ActiveSupport::TestCase"
           end
    word = const.empty? ? rspec_words(first).split(" ").map { |w| w[0].to_s.upcase + w[1..].to_s }.join : const.gsub("::", "")
    word = "Spec" if word.empty?
    cname = word + "Test"
    taken = Dir.glob(File.join(dest, "test/**/*_test.rb")).any? { |f| File.read(f).match?(/^\s*class\s+#{Regexp.escape(cname)}\b/) }
    cname = word + "SpecTest" if taken || names.include?(cname)
    cname = word + "Spec#{names.size + 1}Test" if names.include?(cname)
    names << cname
    # number the groups; gather lets, hooks and examples
    groups = [top]
    rspec_number(top, groups)
    lets = {} # name -> [[gid, body lines]]
    hooks = {} # gid -> [method names or let names]
    afters = {} # gid -> [method names]
    defs = +""
    raws = +""
    examples = [] # [node, gid chain]
    hook_n = 0
    groups.each do |g|
      g.children.each do |c|
        case c.kind
        when "let", "subject"
          name = c.kind == "subject" ? (rspec_first_arg(c.args).delete_prefix(":").empty? ? "subject" : rspec_first_arg(c.args).delete_prefix(":")) : rspec_first_arg(c.args).delete_prefix(":")
          (lets[name] ||= []) << [g.gid, c.body]
          (lets["subject"] ||= []) << [g.gid, [name]] if c.kind == "subject" && name != "subject"
          (hooks[g.gid] ||= []) << name if c.bang
        when "before", "after"
          hook_n += 1
          meth = "rusp_#{c.kind}_#{hook_n}"
          scope = c.args.to_s.strip
          if scope.match?(/\A:(all|context|suite)\z/)
            $cv_rspec_notes << "#{out_rel}: #{c.text}(#{scope}) runs before each test"
          end
          defs << "  def #{meth}\n#{rspec_indent(rspec_body(c.body, const, out_rel, c.line, [""].first(0)), 4)}  end\n\n"
          if c.kind == "before"
            (hooks[g.gid] ||= []) << meth
          else
            (afters[g.gid] ||= []) << meth
          end
        when "example"
          examples << c
        when "raw"
          # (a group's helper methods: public in the test class, whose tests come after them)
          kept = c.body.reject { |l| l.match?(/\A\s*(private|protected|public)\s*\z/) }
          raws << kept.map { |l| "  " + l.sub(/\A#{" " * rspec_indent_of(kept)}/, "") }.join("\n") << "\n\n"
        when "other"
          $cv_rspec_skipped << ["#{out_rel}:#{c.line}", "#{c.text} (shared examples and around hooks have no Minitest form here)"]
        end
      end
    end
    multi = lets.any? { |_k, v| v.map { |x| x[0] }.uniq.size > 1 }
    body = +""
    body << raws.gsub(/^\s+$/, "") unless raws.strip.empty?
    lets.each do |name, list|
      next if name.match?(/\A\d/)
      body << rspec_let_method(name, list, groups, const, out_rel)
    end
    if !lets.key?("subject") && !const.empty? && rspec_uses_subject?(top)
      body << "  def subject\n    @rusp_subject ||= #{const}.new\n  end\n\n"
    end
    body << defs
    seen = [""].first(0)
    examples.each do |ex|
      chain = rspec_chain(ex.parent)
      # (the top group's description is the class's name)
      name = (chain.drop(1).map { |g| rspec_words(rspec_first_arg(g.args)) } + [rspec_example_name(ex)]).reject(&:empty?).join(" ")
      name = "example at line #{ex.line}" if name.strip.empty?
      key = name.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_+|_+\z/, "")
      n = 2
      base_name = name
      while seen.include?(key)
        name = "#{base_name} #{n}"
        key = name.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_+|_+\z/, "")
        n += 1
      end
      seen << key
      why = [""].first(0)
      lines = ex.body.dup
      lines = ["expect(subject).to #{lines.join(" ").strip.sub(/\A(is_expected\.to|should)\s+/, "")}"] if rspec_example_name(ex).start_with?("is expected to ") && !lines.join.include?("expect(")
      lines = ["expect(subject).not_to #{lines.join(" ").strip.sub(/\A(is_expected\.(not_to|to_not)|should_not)\s+/, "")}"] if rspec_example_name(ex).start_with?("is expected not to ")
      conv = rspec_body(lines, const, out_rel, ex.line, why)
      pre = +""
      pre << "@rusp_g = #{ex.parent.gid}\n" if multi
      chain.each { |g| (hooks[g.gid] || []).each { |h| pre << h << "\n" } }
      post = [""].first(0)
      chain.reverse.each { |g| (afters[g.gid] || []).each { |h| post << h } }
      if ex.bang
        why << "pending in RSpec (xit)"
      end
      t = +""
      unless why.empty?
        $cv_rspec_skipped << ["#{out_rel}:#{ex.line}", why.uniq.join("; ")]
        t << "skip #{("rusp convert: " + why.uniq.join("; ")).dump}\n"
      end
      t << pre
      if post.empty?
        t << conv
      else
        t << "begin\n#{rspec_indent(conv, 2)}ensure\n#{post.map { |p| "  #{p}\n" }.join}end\n"
      end
      q = name.include?("'") || name.include?("\\") ? name.gsub("\\", "\\\\\\\\").gsub("\"", "\\\"").gsub("#", "\\#").dump[1..-2].to_s : name
      open = name.include?("'") || name.include?("\\") ? "\"#{q}\"" : "'#{name}'"
      body << "  test #{open} do\n#{rspec_indent(t, 4)}  end\n\n"
    end
    "class #{cname} < #{base}\n#{body.rstrip}\nend\n"
  end

  # Gives each group under G (and G) a number, in order; adds them to LIST.
  #: (RuspCLI::SpecNode, Array[RuspCLI::SpecNode]) -> void
  def self.rspec_number(g, list)
    g.gid = list.index(g).to_i + 1
    g.children.each do |c|
      next unless c.kind == "group"
      list << c
      rspec_number(c, list)
    end
  end

  # The groups from the top one down to G.
  #: (RuspCLI::SpecNode?) -> Array[RuspCLI::SpecNode]
  def self.rspec_chain(g)
    out = [] #: Array[RuspCLI::SpecNode]
    while g && g.kind == "group" && !g.parent.nil?
      out.unshift(g)
      g = g.parent
    end
    out
  end

  # A let (or subject) as a method made once per test: with definitions in
  # several groups, the one nearest the test's group (@rusp_g).
  #: (String, Array[untyped], Array[RuspCLI::SpecNode], String, String) -> String
  def self.rspec_let_method(name, list, groups, const, out_rel)
    ivar = "@rusp_let_#{name.delete_suffix("?").delete_suffix("!")}"
    code = +"  def #{name}\n    return #{ivar} if #{ivar}_set\n\n    #{ivar}_set = true\n"
    gids = list.map { |x| x[0] }.uniq
    if gids.size == 1
      b = rspec_body(list.last[1], const, out_rel, 0, [""].first(0))
      code << "    #{ivar} = begin\n#{rspec_indent(b, 6)}    end\n  end\n\n"
      return code
    end
    code << "    #{ivar} = case @rusp_g\n"
    defs = {} # index of the definition -> gids
    groups.each do |g|
      cur = g
      at = nil
      while cur && cur.kind == "group"
        at = list.rindex { |x| x[0] == cur.gid }
        break unless at.nil?
        cur = cur.parent
      end
      (defs[at] ||= []) << g.gid unless at.nil?
    end
    defs.each do |at, gs|
      b = rspec_body(list[at][1], const, out_rel, 0, [""].first(0))
      code << "    when #{gs.join(", ")}\n#{rspec_indent(b, 6)}"
    end
    code << "    end\n  end\n\n"
  end

  # Does a group use the implicit subject?
  #: (RuspCLI::SpecNode) -> bool
  def self.rspec_uses_subject?(g)
    g.children.any? do |c|
      c.kind == "group" ? rspec_uses_subject?(c) : c.body.any? { |l| l.match?(/\b(subject|is_expected|should(_not)?)\b/) }
    end
  end

  # The first argument of a DSL call's argument list.
  #: (String) -> String
  def self.rspec_first_arg(args)
    s = args.strip
    if (m = s.match(/\A("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')/))
      return m[1].to_s
    end
    s.split(",").first.to_s.strip
  end

  # A description as words: a String's text, a constant's name, a Symbol's.
  #: (String) -> String
  def self.rspec_words(arg)
    a = arg.strip
    a = a[1..-2].to_s if (a.start_with?("\"") && a.end_with?("\"")) || (a.start_with?("'") && a.end_with?("'"))
    a = a.delete_prefix(":")
    a.gsub("\#{", "{").strip
  end

  # An example's own description (a one-liner: what its matcher says).
  #: (RuspCLI::SpecNode) -> String
  def self.rspec_example_name(ex)
    w = rspec_words(rspec_first_arg(ex.args))
    return w unless w.empty?
    b = ex.body.join(" ").strip
    if (m = b.match(/\A(?:is_expected\.(to|not_to|to_not)|(should_not|should))\s+(.*)\z/m))
      neg = m[1].to_s != "to" && !m[1].nil? || m[2].to_s == "should_not"
      return "is expected #{neg ? "not to" : "to"} #{m[3].to_s.gsub(/[():,\[\]"']/, " ").squeeze(" ").strip}"
    end
    ""
  end

  #: (String, Integer) -> String
  def self.rspec_indent(text, n)
    text.lines.map { |l| l.strip.empty? ? "\n" : (" " * n) + l }.join
  end

  #: (Array[String]) -> Integer
  def self.rspec_indent_of(lines)
    ls = lines.reject { |l| l.strip.empty? }
    ls.empty? ? 0 : ls.map { |l| l[/\A */].to_s.length }.min.to_i
  end

  # ---- example bodies ---------------------------------------------------------

  # Body lines -> Minitest, dedented, one string. WHY gets what has no form here.
  #: (Array[String], String, String, Integer, Array[String]) -> String
  def self.rspec_body(lines, const, out_rel, line, why)
    ind = rspec_indent_of(lines)
    ls = lines.map { |l| l.sub(/\A {0,#{ind}}/, "").rstrip }
    out = [""].first(0)
    i = 0
    while i < ls.size
      l = ls[i].to_s
      l = l.gsub(/\bdescribed_class\b/, const) unless const.empty?
      l = l.gsub(/\bis_expected\b/, "expect(subject)")
      l = l.sub(/\A(\s*)pending\b/, "\\1skip")
      l = l.sub(/\A(\s*)aggregate_failures\b.*\bdo\s*\z/, "\\1begin")
      l = l.gsub(/\bbuild_stubbed(_list)?\(/) { "build#{$1}(" }
      l = rspec_traits(l)
      if l.match?(/\b(allow|allow_any_instance_of|expect_any_instance_of|receive|double|instance_double|class_double|object_double|spy|instance_spy|have_received|stub_const)\b\s*[(:]/) ||
         l.match?(/\.to\s+receive\b/)
        why << "RSpec mocks (allow, receive, double): port to Minitest stubs"
        out << l
        i += 1
        next
      end
      # expect { ... } / expect do ... end over several lines
      if (b = l.match(/\A(\s*)expect\s*(\{|do)\s*(\|\s*\|)?\s*\z/))
        j = i + 1
        depth = 1
        closer = nil
        while j < ls.size
          cl = ls[j].to_s
          if (cm = cl.match(/\A\s*(\}|end)\s*\.(to|not_to|to_not)\s+(.*)\z/)) && depth == 1
            closer = cm
            break
          end
          depth += rspec_depth(cl)
          j += 1
        end
        if closer.nil?
          why << "an expect block this conversion does not read"
          out << l
          i += 1
          next
        end
        blk = ls[(i + 1)...j].to_a
        matcher = closer[3].to_s
        k = j
        while (!rspec_balanced?(matcher) || ls[k + 1].to_s.strip.start_with?(".")) && k + 1 < ls.size
          k += 1
          matcher += " " + ls[k].to_s.strip
        end
        res = rspec_assert_block(rspec_body(blk, const, out_rel, line, why), closer[2].to_s != "to", matcher.strip, why)
        res.each_line { |r| out << b[1].to_s + r.chomp }
        i = k + 1
        next
      end
      # a statement that starts with expect(...) or expect { } on one line, or goes on over more
      if l.include?("expect")
        stmt = l
        k = i
        while (!rspec_balanced?(stmt) || stmt.rstrip.end_with?(",", ".", "(") || ls[k + 1].to_s.strip.start_with?(".")) && k + 1 < ls.size
          k += 1
          stmt += " " + ls[k].to_s.strip
        end
        conv = rspec_expects(stmt, why)
        conv.each_line { |r| out << r.chomp }
        i = k + 1
        next
      end
      out << l
      i += 1
    end
    out.map { |x| x + "\n" }.join
  end

  # create(:user, :admin, name: "x") -> create(:user_admin, name: "x") for a trait
  # the factories have (one trait).
  #: (String) -> String
  def self.rspec_traits(l)
    return l unless l.match?(/\b(create|build|create_list|build_list|attributes_for)\(\s*:\w+\s*,\s*:\w+/)
    l.gsub(/\b(create|build|attributes_for)\(\s*:(\w+)\s*,\s*:(\w+)\b/) do
      w = $1.to_s
      f = $2.to_s
      t = $3.to_s
      $cv_rspec_traits.include?("#{f}_#{t}") ? "#{w}(:#{f}_#{t}" : "#{w}(:#{f}, :#{t}"
    end
  end

  # Each expect(...).to M in a line (and its code around it) -> assertions.
  #: (String, Array[String]) -> String
  def self.rspec_expects(line, why)
    pos = line.index(/\bexpect\s*[({]/)
    return line if pos.nil?
    pre = line[0, pos].to_s
    rest = line[pos..].to_s
    k = rest.index(/[({]/).to_i
    open = rest[k].to_s
    grp = rspec_group(rest, k)
    return (why << "an expect this conversion does not read") && line if grp.nil?
    inner = grp[0].to_s
    after = rest[grp[1].to_i + 1..].to_s
    m = after.match(/\A\s*\.(to|not_to|to_not)\s*(.*)\z/)
    if m.nil?
      why << "an expect this conversion does not read"
      return line
    end
    neg = m[1].to_s != "to"
    tail = m[2].to_s
    split = rspec_matcher_end(tail)
    matcher = tail[0, split].to_s.strip
    rest_of_line = tail[split..].to_s
    res = open == "{" ? rspec_assert_block(inner.strip + "\n", neg, matcher, why) : rspec_assert(inner.strip, neg, matcher, why)
    # (code around the expect stays as it was: `list.each { |x| expect(x).to be_valid }`)
    if pre.strip.empty? && rest_of_line.strip.empty?
      return res.lines.map { |r| pre + r.chomp }.join("\n")
    end
    one = res.lines.map(&:chomp).join("; ")
    pre + one + rspec_expects(rest_of_line, why)
  end

  # [the text inside the bracket at S[k], index of its closer] or nil.
  #: (String, Integer) -> Array[untyped]?
  def self.rspec_group(s, k)
    open = s[k].to_s
    close = { "(" => ")", "{" => "}", "[" => "]" }[open]
    return nil if close.nil?
    d = 0
    q = ""
    i = k
    while i < s.length
      ch = s[i].to_s
      if !q.empty?
        i += 1 if ch == "\\"
        q = "" if ch == q
      elsif ch == "\"" || ch == "'"
        q = ch
      elsif ch == "(" || ch == "{" || ch == "["
        d += 1
      elsif ch == ")" || ch == "}" || ch == "]"
        d -= 1
        return [s[k + 1...i].to_s, i] if d == 0
      end
      i += 1
    end
    nil
  end

  # Where a matcher expression ends in S (an unbalanced `}`/`)`, a ` if`, a `;`).
  #: (String) -> Integer
  def self.rspec_matcher_end(s)
    d = 0
    q = ""
    i = 0
    while i < s.length
      ch = s[i].to_s
      if !q.empty?
        i += 1 if ch == "\\"
        q = "" if ch == q
      elsif ch == "\"" || ch == "'"
        q = ch
      elsif ch == "(" || ch == "{" || ch == "["
        d += 1
      elsif ch == ")" || ch == "}" || ch == "]"
        return i if d == 0
        d -= 1
      elsif d == 0 && (ch == ";" || (ch == "#" && s[i - 1].to_s == " "))
        return i
      elsif d == 0 && s[i..].to_s.match?(/\A\s+(if|unless)\s/)
        return i
      end
      i += 1
    end
    s.length
  end

  # [name, args, chains [[name, args]], block, operator form] of a matcher, or nil.
  #: (String) -> Array[untyped]?
  def self.rspec_matcher(src)
    s = src.strip
    m = s.match(/\A(\w+[?!]?)/)
    return nil if m.nil?
    name = m[1].to_s
    k = name.length
    args = ""
    op = ""
    if s[k].to_s == "("
      g = rspec_group(s, k)
      return nil if g.nil?
      args = g[0].to_s
      k = g[1].to_i + 1
    elsif name == "be" && (o = s[k..].to_s.match(/\A\s*(==|===|!=|>=|<=|>|<|=~)\s*(.+)\z/))
      return [name, o[2].to_s.strip, [], "", o[1].to_s]
    elsif s[k..].to_s.match?(/\A\s+[^.{\s]/) && !s[k..].to_s.match?(/\A\s+(do|if|unless)\b/)
      # `eq 5`, `be true`, `include "x"` (the rest of the expression)
      cut = s[k..].to_s
      e = rspec_matcher_end(cut)
      chain_at = cut.index(/\)\.\w|\s\.\w/)
      e = chain_at + 1 if chain_at && chain_at < e && cut[chain_at].to_s == ")"
      args = cut[0, e].to_s.strip
      k += e
    end
    blk = ""
    if (bm = s[k..].to_s.match(/\A\s*\{/))
      g = rspec_group(s, k + bm[0].length - 1)
      return nil if g.nil?
      blk = g[0].to_s.strip
      k = g[1].to_i + 1
    end
    chains = [["", ""]].first(0)
    while (cm = s[k..].to_s.match(/\A\s*\.(\w+[?!]?)/))
      cname = cm[1].to_s
      k += cm[0].length
      carg = ""
      if s[k].to_s == "("
        g = rspec_group(s, k)
        return nil if g.nil?
        carg = g[0].to_s
        k = g[1].to_i + 1
      end
      chains << [cname, carg]
    end
    return nil unless s[k..].to_s.strip.empty?
    [name, args, chains, blk, op]
  end

  # Top-level comma-separated parts of an argument list.
  #: (String) -> Array[String]
  def self.rspec_split_args(s)
    out = [""].first(0)
    d = 0
    q = ""
    cur = +""
    s.each_char do |ch|
      if !q.empty?
        q = "" if ch == q && !cur.end_with?("\\")
      elsif ch == "\"" || ch == "'"
        q = ch
      elsif "([{".include?(ch)
        d += 1
      elsif ")]}".include?(ch)
        d -= 1
      elsif ch == "," && d == 0
        out << cur.strip
        cur = +""
        next
      end
      cur << ch
    end
    out << cur.strip unless cur.strip.empty?
    out
  end

  # (a) when A is not a plain name or call
  #: (String) -> String
  def self.rspec_paren(a)
    a.match?(/\A[@$]?[\w.:\[\]"'?!]+(\([^()]*\))?\z/) ? a : "(#{a})"
  end

  # expect(A).to / not_to MATCHER -> assertion lines (WHY gets it when it has no form).
  #: (String, bool, String, Array[String]) -> String
  def self.rspec_assert(a, neg, matcher, why)
    parts = rspec_split_and(matcher)
    return parts.map { |m| rspec_assert(a, neg, m, why) }.join("\n") if parts.size > 1
    mt = rspec_matcher(matcher)
    return rspec_no(why, matcher, a, neg) if mt.nil?
    name = mt[0].to_s
    args = mt[1].to_s
    chains = mt[2]
    op = mt[4].to_s
    x = a
    argl = rspec_split_args(args)
    value = rspec_value(args)
    return rspec_call(neg ? "refute_operator" : "assert_operator", [x, ":#{op}", args]) unless op.empty?
    yes = neg ? "refute" : "assert"
    case name
    when "eq", "eql", "equal", "be"
      return rspec_call(yes, [x]) if name == "be" && args.empty?
      return rspec_call(neg ? "refute_nil" : "assert_nil", [x]) if args == "nil"
      return rspec_call(neg ? "refute_equal" : "assert_equal", [value, x])
    when "be_truthy" then return rspec_call(yes, [x])
    when "be_falsey", "be_falsy" then return rspec_call(neg ? "assert" : "refute", [x])
    when "be_nil" then return rspec_call(neg ? "refute_nil" : "assert_nil", [x])
    when "be_empty" then return rspec_call(neg ? "refute_empty" : "assert_empty", [x])
    when "be_blank", "be_present" then return rspec_call(yes, ["#{rspec_paren(x)}.#{name.delete_prefix("be_")}?"])
    when "be_a", "be_an", "be_kind_of", "be_a_kind_of" then return rspec_call(neg ? "refute_kind_of" : "assert_kind_of", [args, x])
    when "be_instance_of", "be_an_instance_of" then return rspec_call(neg ? "refute_instance_of" : "assert_instance_of", [args, x])
    when "be_within"
      of = chains.find { |c| c[0] == "of" }
      return rspec_no(why, matcher, a, neg) if of.nil?
      return rspec_call(neg ? "refute_in_delta" : "assert_in_delta", [of[1].to_s, x, args])
    when "be_between" then return rspec_call(yes, ["#{rspec_paren(x)}.between?(#{args})"])
    when "include"
      return argl.map do |e|
        if (kv = e.match(/\A(\w+):\s*(.+)\z/m))
          rspec_call(neg ? "refute_equal" : "assert_equal", [kv[2].to_s, "#{rspec_paren(x)}[:#{kv[1]}]"])
        elsif (kv = e.match(/\A(.+?)\s*=>\s*(.+)\z/m))
          rspec_call(neg ? "refute_equal" : "assert_equal", [kv[2].to_s, "#{rspec_paren(x)}[#{kv[1]}]"])
        else
          rspec_call(neg ? "refute_includes" : "assert_includes", [x, e])
        end
      end.join("\n")
    when "match" then return rspec_call(neg ? "refute_match" : "assert_match", [args, x])
    when "start_with", "end_with" then return rspec_call(yes, ["#{rspec_paren(x)}.#{name}?(#{args})"])
    when "respond_to" then return argl.map { |e| rspec_call(yes, ["#{rspec_paren(x)}.respond_to?(#{e})"]) }.join("\n")
    when "have_key", "include_key" then return rspec_call(yes, ["#{rspec_paren(x)}.key?(#{args})"])
    when "exist" then return rspec_call(yes, ["#{rspec_paren(x)}.exists?#{args.empty? ? "" : "(#{args})"}"])
    when "contain_exactly", "match_array"
      return rspec_no(why, matcher, a, neg) if neg
      return rspec_call("assert_same_elements", [name == "match_array" ? args : "[#{args}]", x])
    when "have_attributes"
      return rspec_no(why, matcher, a, neg) if neg
      return argl.map do |e|
        kv = e.match(/\A(\w+):\s*(.+)\z/m)
        kv.nil? ? rspec_no(why, matcher, a, neg) : rspec_call("assert_equal", [kv[2].to_s, "#{rspec_paren(x)}.#{kv[1]}"])
      end.uniq.join("\n")
    when "have_http_status"
      return rspec_no(why, matcher, a, neg) if neg
      return rspec_call("assert_response", [args])
    when "be_successful", "be_success", "be_ok"
      return neg ? rspec_call("refute_equal", ["200", "#{rspec_paren(x)}.status"]) : rspec_call("assert_response", [":success"])
    when "be_redirect"
      return neg ? rspec_call("refute_includes", ["[301, 302, 303, 307, 308]", "#{rspec_paren(x)}.status"]) : rspec_call("assert_response", [":redirect"])
    when "be_not_found"
      return rspec_no(why, matcher, a, neg) if neg
      return rspec_call("assert_response", [":not_found"])
    when "redirect_to"
      return rspec_no(why, matcher, a, neg) if neg
      return rspec_call("assert_redirected_to", [args])
    when "have_been_enqueued", "have_enqueued_job"
      with = chains.find { |c| c[0] == "with" }
      job = name == "have_enqueued_job" ? args : a
      return rspec_call("assert_no_enqueued", [job]) if neg && with.nil?
      return rspec_no(why, matcher, a, neg) if neg
      return rspec_call("assert_enqueued_with", ["job: #{job}" + (with.nil? ? "" : ", args: [#{with[1]}]")])
    when "all"
      inner = rspec_assert("rusp_each", neg, args, why)
      return "#{rspec_paren(x)}.each do |rusp_each|\n#{rspec_indent(inner + "\n", 2)}end"
    when "satisfy"
      blk = mt[3].to_s
      return rspec_no(why, matcher, a, neg) if blk.empty?
      return rspec_call(yes, ["proc { #{blk} }.call(#{x})"])
    when "validate_presence_of"
      attr = args.delete_prefix(":")
      return rspec_no(why, matcher, a, neg) if neg || !chains.empty?
      return rspec_call("assert_validates_presence", [x, ":#{attr}", "->(r, v) { r.#{attr} = v }"])
    when "validate_inclusion_of"
      attr = args.delete_prefix(":")
      list = chains.find { |c| c[0] == "in_array" }
      return rspec_no(why, matcher, a, neg) if neg || list.nil? || chains.size > 1
      return rspec_call("assert_validates_inclusion", [x, ":#{attr}", list[1].to_s, "->(r, v) { r.#{attr} = v }"])
    when "have_many", "belong_to", "have_one", "have_and_belong_to_many"
      return rspec_no(why, matcher, a, neg) if neg
      macro = { "have_many" => "has_many", "belong_to" => "belongs_to", "have_one" => "has_one", "have_and_belong_to_many" => "has_and_belongs_to_many" }[name]
      return rspec_call("assert_association", ["#{rspec_paren(x)}.class", ":#{args.delete_prefix(":").split(",").first.to_s.strip}", macro.to_s.dump])
    end
    if name.start_with?("be_") && chains.empty?
      return rspec_call(yes, ["#{rspec_paren(x)}.#{name.delete_prefix("be_")}?#{args.empty? ? "" : "(#{args})"}"])
    end
    if name.start_with?("have_") && chains.empty? && !%w[have_content have_text have_css have_selector have_button have_link have_field have_current_path].include?(name)
      return rspec_call(yes, ["#{rspec_paren(x)}.has_#{name.delete_prefix("have_")}?#{args.empty? ? "" : "(#{args})"}"])
    end
    rspec_no(why, matcher, a, neg)
  end

  # NAME(ARG, ARG, ...)
  #: (String, Array[String]) -> String
  def self.rspec_call(name, args)
    "#{name}(#{args.join(", ")})"
  end

  # An expected value as one argument: a Hash's pairs in braces.
  #: (String) -> String
  def self.rspec_value(args)
    parts = rspec_split_args(args)
    hash = parts.size > 1 || parts.any? { |p| p.match?(/\A(\w+:\s|("[^"]*"|'[^']*'|:?\w+)\s*=>)/) }
    hash ? "{ #{args} }" : args
  end

  # A compound matcher's parts (`change { a }.by(1).and change { b }.by(2)`).
  #: (String) -> Array[String]
  def self.rspec_split_and(s)
    out = [""].first(0)
    d = 0
    q = ""
    cur = +""
    i = 0
    while i < s.length
      ch = s[i].to_s
      if !q.empty?
        q = "" if ch == q && s[i - 1].to_s != "\\"
      elsif ch == "\"" || ch == "'"
        q = ch
      elsif "([{".include?(ch)
        d += 1
      elsif ")]}".include?(ch)
        d -= 1
      elsif d == 0 && (m = s[i..].to_s.match(/\A\s*\.and\s+/))
        out << cur.strip
        cur = +""
        i += m[0].length
        next
      end
      cur << ch
      i += 1
    end
    out << cur.strip unless cur.strip.empty?
    out
  end

  #: (Array[String], String, String, bool) -> String
  def self.rspec_no(why, matcher, a, neg)
    why << "the matcher #{matcher[/\A\w+/]} (no Minitest form here)"
    "expect(#{a}).#{neg ? "not_to" : "to"} #{matcher}"
  end

  # expect { BLOCK }.to / not_to MATCHER -> assertion lines.
  #: (String, bool, String, Array[String]) -> String
  def self.rspec_assert_block(blk, neg, matcher, why)
    body = blk.end_with?("\n") ? blk : blk + "\n"
    parts = rspec_split_and(matcher)
    mts = parts.map { |m| rspec_matcher(m) }
    if mts.any?(&:nil?)
      why << "a matcher this conversion does not read (#{matcher[0, 40]})"
      return "#{body}# (rusp convert: expect { }.#{neg ? "not_to" : "to"} #{matcher})\n"
    end
    # change { a } (and change { b }): the values before, the block, the values after
    if mts.all? { |m| m.to_a[0].to_s == "change" }
      pre = +""
      post = +""
      mts.each_with_index do |mt, n|
        expr = mt.to_a[3].to_s
        args = mt.to_a[1].to_s
        if expr.empty? && !args.empty?
          al = rspec_split_args(args)
          expr = "#{al[0]}.#{al[1].to_s.delete_prefix(":")}" if al.size == 2
        end
        return rspec_block_no(why, matcher, body) if expr.empty?
        v = n.zero? ? "rusp_was" : "rusp_was#{n + 1}"
        chains = mt.to_a[2]
        by = chains.find { |c| c[0] == "by" }
        from = chains.find { |c| c[0] == "from" }
        to = chains.find { |c| c[0] == "to" }
        pre << "#{v} = #{expr}\n"
        pre << rspec_call("assert_equal", [from[1].to_s, v]) << "\n" unless from.nil?
        post << if neg
                  rspec_call("assert_equal", [v, expr])
                elsif !by.nil?
                  rspec_call("assert_equal", ["#{v} + (#{by[1]})", expr])
                elsif !to.nil?
                  rspec_call("assert_equal", [to[1].to_s, expr])
                else
                  rspec_call("refute_equal", [v, expr])
                end
        post << "\n"
      end
      return pre + body + post
    end
    return rspec_block_no(why, matcher, body) if mts.size > 1
    mt = mts[0].to_a
    name = mt[0].to_s
    args = mt[1].to_s
    chains = mt[2]
    case name
    when "raise_error", "raise_exception"
      return "assert_nothing_raised do\n#{rspec_indent(body, 2)}end\n" if neg
      al = rspec_split_args(args)
      klass = al[0].to_s.match?(/\A[A-Z]/) ? al[0].to_s : "StandardError"
      msg = al[0].to_s.match?(/\A[A-Z]/) ? al[1].to_s : al[0].to_s
      return "assert_raises(#{klass}) do\n#{rspec_indent(body, 2)}end\n" if msg.empty?
      check = msg.start_with?("/") || msg.start_with?("%r") ? "assert_match(#{msg}, e.message)" : "assert_equal(#{msg}, e.message)"
      return "e = assert_raises(#{klass}) do\n#{rspec_indent(body, 2)}end\n#{check}\n"
    when "have_enqueued_job"
      with = chains.find { |c| c[0] == "with" }
      return "assert_no_enqueued_jobs(only: #{args}) do\n#{rspec_indent(body, 2)}end\n" if neg && with.nil?
      return rspec_block_no(why, matcher, body) if neg
      return "assert_enqueued_with(job: #{args}#{with.nil? ? "" : ", args: [#{with[1]}]"}) do\n#{rspec_indent(body, 2)}end\n"
    when "have_performed_job"
      return rspec_block_no(why, matcher, body) if neg
      return "assert_performed_with(job: #{args}) do\n#{rspec_indent(body, 2)}end\n"
    end
    rspec_block_no(why, matcher, body)
  end

  #: (Array[String], String, String) -> String
  def self.rspec_block_no(why, matcher, body)
    why << "the matcher #{matcher[/\A\w+/]} on a block (no Minitest form here)"
    "#{body}# (rusp convert: expect { }.to #{matcher})\n"
  end
end
