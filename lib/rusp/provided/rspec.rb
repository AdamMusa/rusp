# What an app's RSpec specs call beyond RSpec itself, provided by Rusp for
# `rusp test` (which runs spec/ with the installed rspec-core,
# rspec-expectations and rspec-mocks, on Fluxpinel: cli/rspec.rb). Loaded
# after those gems, before spec/spec_helper.rb and spec/rails_helper.rb.
#
#   each example               the database reset and the fixtures loaded, as a Rusp test's
#   type: :request (spec/requests, spec/controllers, ...)
#                              get / post / patch / put / delete / head, response, session,
#                              cookies, flash, follow_redirect!, the route helpers: Rusp's
#                              integration test; other examples: Rusp's test case (travel_to,
#                              assert_*, the job assertions, ...)
#   have_http_status, redirect_to, be_successful (response.successful?)
#   config.fixture_paths, use_transactional_fixtures, infer_spec_type_from_file_location!,
#   filter_rails_from_backtrace!   accepted (Rusp resets the database before each example)
#   FactoryBot::Syntax::Methods    create / build / create_list / build_list / attributes_for
#                                  over the factories `rusp test` compiles (spec/factories too)
#   Shoulda::Matchers              validate_presence_of, validate_inclusion_of(...).in_array,
#                                  validate_uniqueness_of, validate_length_of, belong_to,
#                                  have_many, have_one
#
# An example reaches the test object's methods through method_missing
# (only for names that object answers; RSpec's own be_* / have_* matchers
# are asked first): Fluxpinel runs it, Spinel never compiles this file.

# (Fluxpinel's Proc has no ruby2_keywords; rspec-mocks marks its proxies with it)
class Proc
  def ruby2_keywords
    self
  end
end

# (a spec's `require Rails.root.join("lib/x")`: Fluxpinel's require takes a String)
module Kernel
  alias rusp_require_path require

  def require(feature)
    rusp_require_path(feature.respond_to?(:to_path) ? feature.to_path : feature)
  end
end

module Rusp
  module RSpecExample
    REQUEST_TYPES = [:request, :controller, :routing, :feature, :system, :api].freeze

    # The Rusp test object behind this example.
    def rusp_test
      @rusp_test ||= begin
        type = self.class.metadata[:type]
        REQUEST_TYPES.include?(type) ? Rusp::IntegrationTest.new : Rusp::TestCase.new
      end
    end

    def method_missing(name, *args, **kw, &blk) # rusp:disable spinel/method-missing (Fluxpinel only)
      if !name.to_s.start_with?("be_", "have_") && rusp_test.respond_to?(name)
        return kw.empty? ? rusp_test.public_send(name, *args, &blk) : rusp_test.public_send(name, *args, **kw, &blk) # rusp:disable spinel/send (Fluxpinel only)
      end
      super
    end

    def respond_to_missing?(name, include_private = false) # rusp:disable spinel/method-missing (Fluxpinel only)
      (!name.to_s.start_with?("be_", "have_") && rusp_test.respond_to?(name)) || super
    end

    # (RSpec's matchers' names win over the test object's: include, match, ...)
    %w[get post patch put delete head response session cookies flash follow_redirect! request].each do |n|
      define_method(n) { |*args, **kw, &blk| kw.empty? ? rusp_test.public_send(n, *args, &blk) : rusp_test.public_send(n, *args, **kw, &blk) } # rusp:disable spinel/define-method, spinel/send (Fluxpinel only)
    end
  end
end

# have_http_status(:ok / 200 / :success / :redirect / :missing): as assert_response reads it
RSpec::Matchers.define :have_http_status do |expected|
  match { |res| Rusp::Testing.status_matches?(expected, res.status) }
  failure_message { |res| "expected the response to have status #{expected.inspect}, got #{res.status}" }
end

# redirect_to(path or URL)
RSpec::Matchers.define :redirect_to do |target|
  match do |res|
    loc = res.location.to_s.sub(%r{\Ahttps?://[^/]+}, "")
    want = target.to_s.sub(%r{\Ahttps?://[^/]+}, "")
    res.status >= 300 && res.status < 400 && loc == want
  end
  failure_message { |res| "expected a redirect to #{target}, got #{res.status} #{res.location}" }
end

module FactoryBot
  # The factories `rusp test` compiles (Rusp.factory in test/factories,
  # FactoryBot.define in spec/factories): create(:user, :admin, name: "x")
  # is create_user_admin(name: "x") -- a trait is a factory of its own.
  module Syntax
    module Methods
      def rusp_factory(kind, name, traits, attrs)
        base = ([name.to_s] + traits.map(&:to_s)).join("_")
        meth = "#{kind}_#{base}"
        raise ArgumentError, "no factory #{base} (spec/factories, test/factories)" unless respond_to?(meth)
        public_send(meth, **attrs) # rusp:disable spinel/send (Fluxpinel only)
      end

      def create(name, *traits, **attrs) = rusp_factory("create", name, traits, attrs)
      def build(name, *traits, **attrs) = rusp_factory("build", name, traits, attrs)
      def build_stubbed(name, *traits, **attrs) = rusp_factory("build", name, traits, attrs)
      def attributes_for(name, *traits, **attrs) = rusp_factory("attributes_for", name, traits, attrs)

      def create_list(name, count, *traits, **attrs)
        (1..count).map { create(name, *traits, **attrs) }
      end

      def build_list(name, count, *traits, **attrs)
        (1..count).map { build(name, *traits, **attrs) }
      end
    end
  end

  def self.define(&blk) = nil
  def self.reload = nil
end

module Shoulda
  module Matchers
    def self.configure
      yield Config.new if block_given?
      nil
    end

    class Config
      def integrate
        yield self if block_given?
      end

      def test_framework(*_a) = nil
      def library(*_a) = nil
    end
  end
end

# shoulda's matchers most specs use
RSpec::Matchers.define :validate_presence_of do |attr|
  match do |record|
    record.public_send("#{attr}=", nil) # rusp:disable spinel/send (Fluxpinel only)
    record.valid?
    record.errors[attr].include?("can't be blank")
  end
  description { "validate that :#{attr} cannot be empty" }
end

RSpec::Matchers.define :validate_inclusion_of do |attr|
  chain(:in_array) { |list| @list = list }
  match do |record|
    ok = @list.to_a.all? do |v|
      record.public_send("#{attr}=", v) # rusp:disable spinel/send (Fluxpinel only)
      record.valid?
      record.errors[attr].empty?
    end
    record.public_send("#{attr}=", "rusp-outside-the-list") # rusp:disable spinel/send (Fluxpinel only)
    record.valid?
    ok && !record.errors[attr].empty?
  end
  description { "validate that :#{attr} is in #{@list.inspect}" }
end

RSpec::Matchers.define :validate_uniqueness_of do |attr|
  chain(:case_insensitive) { @ci = true }
  chain(:scoped_to) { |*s| @scope = s }
  match do |record|
    existing = record.class.where.not(attr => nil).first
    if existing.nil?
      record.save(validate: false)
      existing = record
      record = record.class.new
    end
    value = existing.public_send(attr) # rusp:disable spinel/send (Fluxpinel only)
    value = value.to_s.swapcase if @ci && value.is_a?(String)
    record.public_send("#{attr}=", value) # rusp:disable spinel/send (Fluxpinel only)
    Array(@scope).each { |s| record.public_send("#{s}=", existing.public_send(s)) } # rusp:disable spinel/send (Fluxpinel only)
    record.valid?
    record.errors[attr].any? { |m| m.include?("taken") }
  end
  description { "validate that :#{attr} is unique" }
end

RSpec::Matchers.define :validate_length_of do |attr|
  chain(:is_at_most) { |n| @max = n }
  chain(:is_at_least) { |n| @min = n }
  match do |record|
    ok = true
    unless @max.nil?
      record.public_send("#{attr}=", "x" * (@max + 1)) # rusp:disable spinel/send (Fluxpinel only)
      record.valid?
      ok &&= !record.errors[attr].empty?
    end
    unless @min.nil? || @min.zero?
      record.public_send("#{attr}=", "x" * (@min - 1)) # rusp:disable spinel/send (Fluxpinel only)
      record.valid?
      ok &&= !record.errors[attr].empty?
    end
    ok
  end
end

{ belong_to: "belongs_to", have_many: "has_many", have_one: "has_one", have_and_belong_to_many: "has_and_belongs_to_many" }.each do |name, macro|
  RSpec::Matchers.define name do |assoc|
    chain(:dependent) { |_d| nil }
    chain(:optional) { |*_o| nil }
    chain(:class_name) { |_c| nil }
    chain(:through) { |_t| nil }
    match do |record|
      klass = record.is_a?(Class) ? record : record.class
      a = klass.reflect_on_association(assoc)
      !a.nil? && a.macro.to_s == macro
    end
    description { "#{macro} :#{assoc}" }
  end
end

RSpec.configure do |config|
  config.include Rusp::RSpecExample
  config.include FactoryBot::Syntax::Methods
  config.before(:each) do
    Rusp::TestDB.reset if defined?(Rusp::TestDB)
    RuspFixtures.load if defined?(RuspFixtures)
  end
  # the example type from its folder, as rspec-rails infers it
  { "requests" => :request, "request" => :request, "controllers" => :controller, "routing" => :routing, "system" => :system,
    "features" => :feature, "models" => :model, "mailers" => :mailer, "jobs" => :job, "helpers" => :helper, "views" => :view }.each do |dir, type|
    config.define_derived_metadata(file_path: %r{/spec/#{dir}/}) { |m| m[:type] ||= type }
  end
end

# rspec-rails' settings: nothing to set (Rusp resets the database before each example)
class RSpec::Core::Configuration
  def fixture_paths=(_v)
    nil
  end
  def fixture_path=(_v)
    nil
  end
  def use_transactional_fixtures=(_v)
    nil
  end
  def use_active_record=(_v)
    nil
  end
  def infer_spec_type_from_file_location! = nil
  def filter_rails_from_backtrace! = nil
  def global_fixtures=(_v)
    nil
  end
end
