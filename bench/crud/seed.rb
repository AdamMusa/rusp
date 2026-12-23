# Creates the CRUD benchmark database, deterministically: the same bytes in
# every row on every machine (no Random, no clock). See SPEC.md.
#
#   ruby bench/crud/seed.rb [path]     # default bench/crud/seed.sqlite3
#
# 50 authors, 10,000 articles. Titles, bodies and author names contain
# JSON-relevant and HTML-special characters and UTF-8. bench/crud_run.rb
# copies this pristine file to a working copy before each server, so every
# server starts from the same state.
require "sqlite3"

PATH = ARGV[0] || File.join(__dir__, "seed.sqlite3")
AUTHORS = 50
ARTICLES = 10_000

# 64-bit LCG (Knuth MMIX constants); the top 31 bits are the output
# (the same generator as bench/page/seed.rb).
class Lcg
  def initialize(seed) = @x = seed
  def next_int(n)
    @x = (@x * 6364136223846793005 + 1442695040888963407) & 0xFFFF_FFFF_FFFF_FFFF
    (@x >> 33) % n
  end
end

FIRST = %w[Ada Grace Linus Yukihiro Barbara Ken Dennis Margaret Alan Radia Guido Bjarne Frances Edsger Donald
           Hedy Katherine John Sophie Tim].freeze
LAST = ["Lovelace", "Hopper", "Torvalds", "Matsumoto", "Liskov", "Thompson", "Ritchie", "Hamilton", "Kay",
        "Perlman", "O'Brien", "van Rossum", "Allen", "Dijkstra", "Knuth", "Lamarr", "Johnson", "Backus",
        "Wilson", "Berners-Lee"].freeze
SPECIAL_AUTHORS = { 3 => %(Zoë "Zed" D'Amato), 7 => "Bobby <Tables>", 11 => "R&D Bot", 42 => "Ünïcödé Ümläut",
                    17 => "back\\slash \"Quote\" Smith" }.freeze

WORDS = %w[the a deploy is green again we shipped new release build failed on CI and fixed it
           please review my pull request when you have a minute standup moved to ten thirty lunch
           anyone coffee tests pass locally but not on main database migration took forever
           latency p99 looks fine now rollback cache warmed up queue drained ok thanks great
           ship it LGTM merged hotfix staging production incident resolved postmortem tomorrow].freeze
SPICY = ["it's", "don't", "<b>bold</b>", "a & b", "\"quoted\"", "x < y", "y > z", "<script>alert('xss')</script>",
         "café", "naïve", "日本語", "—", "fish & chips", "&amp;", "R&D", "a/b", "C:\\path", "5 > 3 && 2 < 4",
         "<a href=\"/x?a=1&b=2\">link</a>", "🔥"].freeze

def text(rng, min, max)
  target = min + rng.next_int(max - min + 1)
  s = +""
  loop do
    w = rng.next_int(6).zero? ? SPICY[rng.next_int(SPICY.size)] : WORDS[rng.next_int(WORDS.size)]
    break if s.bytesize + 1 + w.bytesize > target && s.bytesize >= min
    s << " " unless s.empty?
    s << w
  end
  s[0] = s[0].upcase if s[0] =~ /[a-z]/
  s
end

# 2024-01-01 00:00:00 UTC plus 61 s per article: monotonic, unique.
BASE = Time.utc(2024, 1, 1, 0, 0, 0)
def ts(sec) = (BASE + sec).strftime("%Y-%m-%d %H:%M:%S")

[PATH, "#{PATH}-wal", "#{PATH}-shm", "#{PATH}-journal"].each { |f| File.delete(f) if File.exist?(f) }
db = SQLite3::Database.new(PATH)
# The schema bench/crud-facet's migrations create (Facet's DDL), and
# Facet's schema_migrations table recording them as applied.
db.execute_batch(<<~SQL)
  PRAGMA journal_mode = WAL;
  CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY);
  INSERT INTO schema_migrations (version) VALUES (20261223000001), (20261223000002);
  CREATE TABLE "authors" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" varchar NOT NULL,
    "created_at" datetime NOT NULL, "updated_at" datetime NOT NULL);
  CREATE TABLE "articles" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "title" varchar(200) NOT NULL, "body" TEXT,
    "author_id" INTEGER NOT NULL REFERENCES "authors"("id") ON DELETE CASCADE,
    "published" BOOLEAN NOT NULL DEFAULT 0, "created_at" datetime NOT NULL, "updated_at" datetime NOT NULL);
  CREATE INDEX "index_articles_on_author_id" ON "articles" ("author_id");
SQL

rng = Lcg.new(20261223)
db.transaction do
  (1..AUTHORS).each do |i|
    name = SPECIAL_AUTHORS[i] || "#{FIRST[(i - 1) % FIRST.size]} #{LAST[(i * 7) % LAST.size]}"
    db.execute("INSERT INTO authors (id, name, created_at, updated_at) VALUES (?, ?, ?, ?)", [i, name, ts(0), ts(0)])
  end
  (1..ARTICLES).each do |i|
    title = text(rng, 20, 90)
    body = (i % 50).zero? ? nil : text(rng, 100, 400) + "."
    author = rng.next_int(AUTHORS) + 1
    published = rng.next_int(4).zero? ? 0 : 1
    created = ts(i * 61)
    updated = (i % 7).zero? ? ts(i * 61 + 3600) : created
    db.execute("INSERT INTO articles (id, title, body, author_id, published, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
               [i, title, body, author, published, created, updated])
  end
end
db.execute("ANALYZE")
db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
db.close
puts "#{PATH}: #{AUTHORS} authors, #{ARTICLES} articles, #{(File.size(PATH) / 1024.0).round} KB"
