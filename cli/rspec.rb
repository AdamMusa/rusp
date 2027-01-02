# `rusp test` runs an app's RSpec specs (spec/**/*_spec.rb) as they are,
# with the rspec-core, rspec-expectations and rspec-mocks installed on this
# machine, on Fluxpinel, after the app's Minitest-style tests (test/):
#
#   rusp test                          test/ then spec/
#   rusp test spec/models/plan_spec.rb one spec file (any argument under spec/ or ending in _spec.rb
#                                      goes to RSpec, with its :LINE)
#
# What a spec calls beyond RSpec comes from lib/rusp/provided/rspec.rb:
# request examples on Rusp's integration test, the database reset before
# each example, FactoryBot's calls over the factories `rusp test`
# compiles, the common validation and association matchers.
# spec/spec_helper.rb and spec/rails_helper.rb run from copies without
# their requires of the old stack (the program has loaded the app and RSpec
# already); the specs run as they are.
#
# Fluxpinel runs RSpec's code as it is, except a few lines, rewritten in a
# copy of each gem's lib/ (tmp/rusp/rspec/, RSPEC_GEM_PATCHES): a class
# whose superclass is a builtin (Module, Mutex) has no Fluxpinel form, and
# Fluxpinel has no Ripper; autoloads become requires after the gems load.
module RuspCLI
  RSPEC_GEMS = %w[rspec-support rspec-core rspec-expectations rspec-mocks diff-lcs]

  # [gem, file under lib/, text, replacement]
  RSPEC_GEM_PATCHES = [
    ["rspec-core", "rspec/core/shared_example_group.rb", "class SharedExampleGroupModule < Module", "class SharedExampleGroupModule"],
    ["rspec-mocks", "rspec/mocks/verifying_double.rb", "class ClassVerifyingDouble < Module", "class ClassVerifyingDouble"],
    ["rspec-mocks", "rspec/mocks/method_double.rb", "RSpecPrependedModule = Class.new(Module)", "RSPEC_PREPENDED_MODULES = []"],
    ["rspec-mocks", "rspec/mocks/method_double.rb", "return mod if RSpecPrependedModule === mod", "return mod if RSPEC_PREPENDED_MODULES.include?(mod)"],
    ["rspec-mocks", "rspec/mocks/method_double.rb", "RSpecPrependedModule.new.tap do |mod|", "Module.new.tap do |mod|\n            RSPEC_PREPENDED_MODULES << mod"],
    ["rspec-support", "rspec/support/reentrant_mutex.rb",
     "      class Mutex < ::Mutex\n        # If you mock Mutex.new you break our usage of Mutex, so\n        # instead we capture the original method to return Mutexes.\n" \
     "        NEW_MUTEX_METHOD = Mutex.method(:new)\n\n        def self.new\n          NEW_MUTEX_METHOD.call\n        end\n      end",
     "      Mutex = ::Mutex"],
    # (Fluxpinel has no Ripper: a failure's message quotes the expectation without parsing its source)
    ["rspec-support", "rspec/support/ruby_features.rb", "      ripper_requirements.push(false) if Ruby.truffleruby?",
     "      ripper_requirements.push(false) if Ruby.truffleruby?\n      ripper_requirements.push(false) # (Fluxpinel: no Ripper)"]
  ]

  #: () -> Array[String]
  def self.spec_files
    Dir.glob("spec/**/*_spec.rb").sort.reject { |f| f.start_with?("spec/fixtures/") }
  end

  # The lib/ folders of the rspec gems, copied under tmp/rusp/rspec with
  # RSPEC_GEM_PATCHES applied (once per gem version).
  #: () -> Array[String]
  def self.rspec_gem_roots
    out = [""].first(0)
    RSPEC_GEMS.each do |name|
      spec = begin
        Gem::Specification.find_by_name(name)
      rescue Gem::MissingSpecError, Gem::LoadError
        nil
      end
      die("rusp test: spec/ needs the #{name} gem (gem install rspec), which is not installed") if spec.nil?
      dest = File.join(gen_dir, "rspec", "#{name}-#{spec.version}")
      lib = File.join(dest, "lib")
      unless File.exist?(File.join(dest, ".done"))
        Dir.glob(File.join(spec.full_gem_path, "lib/**/*")).each do |f|
          next if File.directory?(f)
          to = File.join(lib, f.delete_prefix(File.join(spec.full_gem_path, "lib") + "/"))
          mkdir_p(File.dirname(to))
          text = File.binread(f)
          # (autoloads commented out: the test program requires their files after the gems, rspec_autoloads)
          text = rspec_gem_source(text) if f.end_with?(".rb")
          File.write(to, text)
        end
        RSPEC_GEM_PATCHES.each do |p|
          next unless p[0] == name
          path = File.join(lib, p[1])
          next unless File.exist?(path)
          text = File.read(path)
          if text.include?(p[2])
            File.write(path, text.sub(p[2], p[3]))
          else
            warn_msg "rusp test: #{name} #{spec.version}: #{p[1]} has changed (#{p[2].lines.first.to_s.strip} not found); RSpec may not load"
          end
        end
        File.write(File.join(dest, ".done"), "")
      end
      out << File.expand_path(lib)
    end
    out
  end

  # A file of the rspec gems as Fluxpinel runs it: its autoloads commented
  # out (the test program requires their files after the gems:
  # rspec_autoloads), and a rescue by a module with its own === (which
  # Fluxpinel's rescue does not ask) as a rescue of Exception that raises
  # again what RSpec must not rescue.
  #: (String) -> String
  def self.rspec_gem_source(text)
    t = text.gsub(/^(\s*)(autoload\s+:\w+,\s*["'][\w\/]+["'])/) { "#{$1}nil # #{$2}" }
    t.gsub(/^(\s*)rescue\s+(?:::RSpec::)?(?:Support::)?(?:AllExceptionsExceptOnesWeMustNotRescue|AllExceptionsExcludingDangerousOnesOnRubiesThatAllowIt)\s*=>\s*(\w+)\s*$/) do
      ind = Regexp.last_match(1).to_s
      v = Regexp.last_match(2).to_s
      "#{ind}rescue ::Exception => #{v}\n#{ind}  raise #{v} if ::RSpec::Support::AllExceptionsExceptOnesWeMustNotRescue::AVOID_RESCUING.any? { |rusp_c| rusp_c === #{v} }"
    end
  end

  # The features the rspec gems name in `autoload :X, "feature"`, in order.
  #: () -> Array[String]
  def self.rspec_autoloads
    out = [""].first(0)
    rspec_gem_roots.each do |lib|
      %w[rspec/support.rb rspec/core.rb rspec/core/formatters.rb rspec/expectations.rb rspec/matchers/built_in.rb rspec/mocks.rb].each do |f|
        path = File.join(lib, f)
        next unless File.exist?(path)
        File.read(path).scan(/^\s*nil # autoload\s+:\w+,\s*["']([\w\/]+)["']/).each { |m| out << m[0].to_s unless out.include?(m[0].to_s) }
      end
    end
    out
  end

  # spec/spec_helper.rb and spec/rails_helper.rb as the test program loads
  # them: requires of the old stack left out, line for line.
  #: (String) -> String
  def self.rspec_helper_source(src)
    src.lines.map do |l|
      if l.match?(/\A\s*require(_relative)?\s*\(?\s*["'](rails_helper|spec_helper|rspec\/rails|rspec\/autorun|rails\/all|[.\/]*config\/environment|factory_bot\w*|shoulda[\w\/-]*|capybara[\w\/]*|simplecov|webmock\/rspec|database_cleaner[\w\/-]*)["']\s*\)?\s*\z/)
        "\n"
      elsif l.match?(/\A\s*abort\(.*Rails\.env\.production\?/)
        "\n"
      else
        l.gsub("ActiveRecord::Migration.maintain_test_schema!", "nil").gsub("ActiveRecord::PendingMigrationError", "StandardError")
      end
    end.join
  end

  # The test program's lines for spec/ (after Rusp's test support and the
  # factories): the gems, Rusp's part, the helpers, then each spec file.
  #: (String) -> String
  def self.rspec_program_lines(root)
    m = +""
    rspec_gem_roots.each { |d| m << "$LOAD_PATH.unshift(#{d.dump})\n" }
    m << "require \"rspec/core\"\nrequire \"rspec/expectations\"\nrequire \"rspec/mocks\"\n"
    # the files RSpec autoloads, loaded now (Fluxpinel resolves an autoload only in part)
    rspec_autoloads.each { |f| m << "require #{f.dump}\n" }
    m << "require_relative #{File.join(RUSP_HOME, "lib/rusp/provided/rspec").dump}\n"
    # the helpers' copies first on the load path: a spec's `require "rails_helper"` loads the copy
    m << "$LOAD_PATH.unshift(#{File.join(root, "spec").dump})\n"
    m << "$LOAD_PATH.unshift(#{File.join(root, gen_dir, "spec").dump})\n"
    helpers = %w[spec/spec_helper.rb spec/rails_helper.rb].select { |f| File.exist?(f) }
    helpers.each do |f|
      copy = File.join(gen_dir, f)
      mkdir_p(File.dirname(copy))
      File.write(copy, rspec_helper_source(File.read(f)))
    end
    helpers.each { |f| m << "require #{File.basename(f, ".rb").dump}\n" }
    m
  end

  # The test suite's ending when there are specs: the Minitest-style tests
  # (if any), then RSpec on the spec files (or the ones the arguments name);
  # the exit status fails when either did.
  #: (Integer, Integer) -> String
  def self.rspec_suite_end(tests, files)
    root = Dir.pwd
    copies = spec_files.map { |f| File.join(root, f) }
    s = +"rusp_spec_args = ARGV.select { |a| a.start_with?(\"spec/\") || a.include?(\"_spec.rb\") }\n"
    s << "rusp_test_args = ARGV - rusp_spec_args\n"
    s << "rusp_code = 0\n"
    if tests > 0
      s << "if rusp_spec_args.empty?\n"
      s << "  rusp_runner = Rusp::TestRunner.new(rusp_test_args)\n"
      s << "  puts \"Running #{tests} tests from #{files} files\"\n"
      s << "  RuspTestSuite.run_all(rusp_runner)\n"
      s << "  rusp_code = rusp_runner.finish\nend\n"
    end
    s << "rusp_specs = rusp_spec_args.empty? ? #{copies.inspect} : rusp_spec_args.map { |a| File.join(#{root.dump}, a) }\n"
    s << "rusp_options = rusp_test_args.select { |a| a.start_with?(\"-\") }\n"
    s << "$rusp_cli_report_off = true # (RSpec reports the errors in loading a spec and in its examples)\n"
    s << "rusp_code2 = RSpec::Core::Runner.run(rusp_options + rusp_specs)\n"
    s << "exit(rusp_code != 0 ? rusp_code : rusp_code2)\n"
    s
  end

  # spec/factories as Rusp.factory source (cli/convert_rspec.rb reads FactoryBot's).
  #: () -> Array[Array[String]]
  def self.rspec_factory_sources
    (Dir.glob("spec/factories/**/*.rb").sort + Dir.glob("spec/factories.rb")).map { |f| [f, convert_rspec_factories(File.read(f), f)] }
  end
end
