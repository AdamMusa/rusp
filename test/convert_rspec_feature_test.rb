# An app tested with RSpec, converted and tested:
#
# - `rusp convert` copies spec/ as it is, and `rusp test` runs the specs
#   with the installed rspec-core, rspec-expectations and rspec-mocks on
#   Fluxpinel (cli/rspec.rb, lib/rusp/provided/rspec.rb): request specs on
#   Rusp's integration test, have_http_status / redirect_to, RSpec's mocks
#   (allow ... to receive), FactoryBot's create / build over spec/factories
#   (a trait: create(:book, :classic)), shoulda's validate_presence_of /
#   validate_inclusion_of / belong_to, spec_helper and rails_helper as they
#   are, the database reset before each example.
# - `rusp convert --to-minitest` writes them as Minitest tests instead
#   (cli/convert_rspec.rb): groups flattened, lets and hooks scoped,
#   matchers as assertions, FactoryBot's factories as Rusp.factory; RSpec
#   mocks and xit kept with a skip, listed in CONVERSION.md.
#
# Fluxpinel runs the tests (no Spinel compile). Needs the rspec gems
# installed (gem install rspec); skipped otherwise.
#
#   ruby test/convert_rspec_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "exe/rusp")
WORK = Dir.mktmpdir("rusp-convert-rspec")
SRC = File.join(WORK, "shelf-rails")
DEST = File.join(WORK, "shelf")
ENV_RUSP = { "RUSP_SKIP_SPINEL_CHECK" => "1", "LANG" => "en_US.UTF-8", "RUSP_GEMS_PROBE_TIMEOUT" => "1" }.freeze
Minitest.after_run { FileUtils.rm_rf(WORK) }

def src(rel, text)
  path = File.join(SRC, rel)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, text)
end

src("Gemfile", <<~RUBY)
  source "https://rubygems.org"
  gem "rails", "~> 8.1.1"
  gem "sqlite3", ">= 2.1"
  group :development, :test do
    gem "rspec-rails"
    gem "factory_bot_rails"
    gem "shoulda-matchers"
  end
RUBY
src("config/application.rb", <<~RUBY)
  require_relative "boot"
  require "rails/all"
  Bundler.require(*Rails.groups)
  module Shelf
    class Application < Rails::Application
      config.load_defaults 8.1
    end
  end
RUBY
src("config/database.yml", "default: &default\n  adapter: sqlite3\ndevelopment:\n  <<: *default\n  database: storage/development.sqlite3\n" \
                           "test:\n  <<: *default\n  database: storage/test.sqlite3\n")
src("config/routes.rb", <<~RUBY)
  Rails.application.routes.draw do
    resources :books, only: [:index, :create]
  end
RUBY
src("db/migrate/20260101000001_create_authors.rb", <<~RUBY)
  class CreateAuthors < ActiveRecord::Migration[8.1]
    def change
      create_table :authors do |t|
        t.string :name
        t.timestamps
      end
    end
  end
RUBY
src("db/migrate/20260101000002_create_books.rb", <<~RUBY)
  class CreateBooks < ActiveRecord::Migration[8.1]
    def change
      create_table :books do |t|
        t.string :title
        t.string :kind
        t.integer :year
        t.references :author
        t.timestamps
      end
    end
  end
RUBY
src("app/models/application_record.rb", "class ApplicationRecord < ActiveRecord::Base\n  primary_abstract_class\nend\n")
src("app/models/author.rb", "class Author < ApplicationRecord\n  has_many :books\nend\n")
src("app/models/book.rb", <<~RUBY)
  class Book < ApplicationRecord
    KINDS = %w[novel poem essay].freeze
    belongs_to :author
    validates :title, presence: true
    validates :kind, inclusion: { in: KINDS }

    def classic?
      year.to_i < 1900
    end

    def shelve!
      raise ArgumentError, "no title to shelve" if title.to_s.empty?
      update!(kind: "essay")
    end
  end
RUBY
src("app/controllers/application_controller.rb", "class ApplicationController < ActionController::Base\nend\n")
src("app/controllers/books_controller.rb", <<~RUBY)
  class BooksController < ApplicationController
    def index
      render plain: Book.order(:id).map(&:title).join(",")
    end

    def create
      book = Book.new(title: params[:title], kind: "novel", author: Author.first)
      if book.save
        redirect_to books_path
      else
        head :unprocessable_entity
      end
    end
  end
RUBY
src("spec/rails_helper.rb", <<~RUBY)
  require "spec_helper"
  ENV["RAILS_ENV"] ||= "test"
  require_relative "../config/environment"
  require "rspec/rails"
  RSpec.configure do |config|
    config.include FactoryBot::Syntax::Methods
    config.use_transactional_fixtures = true
  end
  Shoulda::Matchers.configure do |config|
    config.integrate do |with|
      with.test_framework :rspec
      with.library :rails
    end
  end
RUBY
src("spec/spec_helper.rb", "RSpec.configure do |config|\n  config.order = :random\nend\n")
src("spec/factories/authors.rb", <<~RUBY)
  FactoryBot.define do
    factory :author do
      sequence(:name) { |i| "Author \#{i}" }
    end
  end
RUBY
src("spec/factories/books.rb", <<~RUBY)
  FactoryBot.define do
    factory :book do
      sequence(:title) { |n| "Book \#{n}" }
      kind { "novel" }
      year { 2001 }
      association :author

      trait :classic do
        year { 1850 }
      end

      factory :poem do
        kind { "poem" }
      end
    end
  end
RUBY
src("spec/models/book_spec.rb", <<~'RUBY')
  require "rails_helper"

  RSpec.describe Book, type: :model do
    let(:author) { create(:author, name: "Ann") }
    subject { build(:book, author: author) }

    describe "validations" do
      it { should validate_presence_of(:title) }
      it { should validate_inclusion_of(:kind).in_array(Book::KINDS) }
      it { should belong_to(:author) }
      it { is_expected.to be_valid }
    end

    describe "#classic?" do
      let(:book) { create(:book, year: 2020) }

      it "is false for a new book" do
        expect(book).not_to be_classic
        expect(book.title).to match(/\ABook \d+\z/)
      end

      context "with the classic trait" do
        let(:book) { create(:book, :classic) }

        it "is true" do
          expect(book.classic?).to be true
          expect(book).to have_attributes(year: 1850, kind: "novel")
        end
      end
    end

    describe "#shelve!" do
      before do
        @shelved = []
      end

      after do
        @shelved.clear
      end

      context "with a title" do
        let!(:book) { create(:book, author: author) }

        before { @shelved << book.id }

        it "makes it an essay" do
          expect { book.shelve! }.to change { book.reload.kind }.from("novel").to("essay")
          expect(@shelved).to eq([book.id])
        end
      end

      it "refuses a book without a title" do
        book = build(:book, title: "")
        expect {
          book.shelve!
        }.to raise_error(ArgumentError, "no title to shelve")
      end
    end

    it "counts the books an author has" do
      expect { create(:book, author: author) }.to change(Book, :count).by(1)
        .and change { author.books.count }.by(1)
      expect(author.books.map(&:title)).to all(start_with("Book"))
      expect(Author.all).to contain_exactly(author)
      expect(described_class.count).to be >= 1
    end

    it "makes poems" do
      expect(create(:poem).kind).to eq("poem")
      expect(Book::KINDS).to include("poem", "essay")
      expect({ "kind" => "poem", year: 1 }).to include("kind" => "poem", year: 1)
    end

    it "talks to a service" do
      allow(Book).to receive(:count).and_return(99)
      expect(Book.count).to eq(99)
    end

    xit "is pending"
  end
RUBY
src("spec/requests/books_spec.rb", <<~'RUBY')
  require "rails_helper"

  RSpec.describe "Books", type: :request do
    let!(:author) { create(:author) }

    describe "GET /books" do
      it "lists the titles" do
        create(:book, title: "Dune", author: author)
        get books_path
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Dune")
      end
    end

    describe "POST /books" do
      it "creates a book and redirects" do
        expect {
          post books_path, params: { title: "Emma" }
        }.to change(Book, :count).by(1)
        expect(response).to redirect_to(books_path)
      end

      it "refuses a book without a title" do
        post books_path, params: { title: "" }
        expect(response).to have_http_status(:unprocessable_entity)
      end
    end
  end
RUBY

MT = File.join(WORK, "shelf-minitest")
OUT, STATUS = Open3.capture2e(ENV_RUSP, RbConfig.ruby, RUSP, "convert", SRC, DEST, "--no-check", chdir: WORK)
MT_OUT, MT_STATUS = Open3.capture2e(ENV_RUSP, RbConfig.ruby, RUSP, "convert", SRC, MT, "--no-check", "--to-minitest", chdir: WORK)
RSPEC = %w[rspec-core rspec-expectations rspec-mocks rspec-support diff-lcs].all? do |g|
  Gem::Specification.find_by_name(g)
rescue Gem::MissingSpecError
  false
end

class ConvertRspecTest < Minitest::Test
  def read(rel, root = DEST)
    File.read(File.join(root, rel))
  end

  def test_spec_is_copied_as_it_is
    assert STATUS.success?, OUT
    %w[spec/models/book_spec.rb spec/requests/books_spec.rb spec/rails_helper.rb spec/spec_helper.rb spec/factories/books.rb].each do |f|
      assert_equal File.read(File.join(SRC, f)), read(f), f
    end
    refute File.exist?(File.join(DEST, "test/models/book_test.rb"))
    refute_match(/^\s*gem "rspec-rails"/, read("Gemfile"))
    assert_includes read("CONVERSION.md"), "spec/ is copied as it is: `rusp test` runs the specs"
  end

  def test_rusp_test_runs_the_specs
    skip "the rspec gems are not installed (gem install rspec)" unless RSPEC
    assert STATUS.success?, OUT
    out, st = Open3.capture2e(ENV_RUSP, RbConfig.ruby, RUSP, "test", chdir: DEST)
    assert st.success?, out
    assert_match "15 examples, 0 failures, 1 pending", out
    out, st = Open3.capture2e(ENV_RUSP, RbConfig.ruby, RUSP, "test", "spec/requests/books_spec.rb", chdir: DEST)
    assert st.success?, out
    assert_match "3 examples, 0 failures", out
  end

  def test_to_minitest
    assert MT_STATUS.success?, MT_OUT
    model = read("test/models/book_test.rb", MT)
    assert_includes model, "class BookTest < ActiveSupport::TestCase"
    assert_includes model, "test '#classic? with the classic trait is true' do"
    assert_includes model, "create(:book_classic)"
    assert_includes model, "assert_raises(ArgumentError) do"
    assert_includes model, 'skip "rusp convert: RSpec mocks'
    assert_includes read("test/integration/books_test.rb", MT), "class BooksTest < ActionDispatch::IntegrationTest"
    facts = read("test/factories/books.rb", MT)
    assert_includes facts, "Rusp.factory :book do"
    assert_includes facts, "title { |n| \"Book \#{n}\" }"
    assert_includes facts, "Rusp.factory :book_classic, parent: :book do"
    assert_includes facts, "Rusp.factory :poem, parent: :book do"
    assert_includes read("test/factories/authors.rb", MT), "name { |n| i = n; \"Author \#{i}\" }"
    assert_includes read("test/test_helper.rb", MT), "module RSpecAssertions"
    refute File.exist?(File.join(MT, "spec"))
    report = read("CONVERSION.md", MT)
    assert_includes report, "2 RSpec spec files became Minitest tests"
    assert_includes report, "RSpec mocks (allow, receive, double)"
    out, st = Open3.capture2e(ENV_RUSP, RbConfig.ruby, RUSP, "test", chdir: MT)
    assert st.success?, out
    assert_match "15 runs", out
    assert_match " 0 failures, 0 errors, 2 skips", out
  end
end
