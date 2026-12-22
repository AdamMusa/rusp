# Creates the "room page" benchmark database, deterministically: the same
# bytes in every row on every machine (no Random, no clock). See SPEC.md.
#
#   ruby bench/page/seed.rb [path]     # default bench/page/campfire.sqlite3
#
# 60 users, 1 room, 5,000 messages of 150-250 bytes. Bodies, user names and
# the room name contain HTML-special characters (& < > " ') and some UTF-8,
# so escaping is exercised on every page.
require "sqlite3"

PATH = ARGV[0] || File.join(__dir__, "campfire.sqlite3")
USERS = 60
MESSAGES = 5_000

# 64-bit LCG (Knuth MMIX constants); the top 31 bits are the output.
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
SPECIAL_USERS = { 7 => %(Zoë "Zed" D'Amato), 13 => "Bobby <Tables>", 21 => "R&D Bot", 42 => "Ünïcödé Ümläut" }.freeze

WORDS = %w[the a deploy is green again we shipped new release build failed on CI and fixed it
           please review my pull request when you have a minute standup moved to ten thirty lunch
           anyone coffee tests pass locally but not on main database migration took forever
           latency p99 looks fine now rollback cache warmed up queue drained ok thanks great
           ship it LGTM merged hotfix staging production incident resolved postmortem tomorrow].freeze
SPICY = ["it's", "don't", "<b>bold</b>", "a & b", "\"quoted\"", "x < y", "y > z", "<script>alert('xss')</script>",
         "café", "naïve", "日本語", "—", "fish & chips", "&amp;", "R&D", "<br>", "'single'", "5 > 3 && 2 < 4",
         "<a href=\"/x?a=1&b=2\">link</a>", "🔥"].freeze

def body_for(rng)
  target = 150 + rng.next_int(101) # 150..250 bytes
  s = +""
  loop do
    w = rng.next_int(6).zero? ? SPICY[rng.next_int(SPICY.size)] : WORDS[rng.next_int(WORDS.size)]
    break if s.bytesize + 1 + w.bytesize > target && s.bytesize >= 150
    s << " " unless s.empty?
    s << w
  end
  s[0] = s[0].upcase if s[0] =~ /[a-z]/
  s << "."
end

# 2026-01-05 09:00:00 UTC plus 61 s per message: monotonic, unique.
BASE = Time.utc(2026, 1, 5, 9, 0, 0)
def ts(i) = (BASE + i * 61).strftime("%Y-%m-%d %H:%M:%S")

[PATH, "#{PATH}-wal", "#{PATH}-shm", "#{PATH}-journal"].each { |f| File.delete(f) if File.exist?(f) }
db = SQLite3::Database.new(PATH)
db.execute_batch(<<~SQL)
  PRAGMA journal_mode = WAL;
  CREATE TABLE users (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" TEXT NOT NULL,
    "created_at" TEXT NOT NULL, "updated_at" TEXT NOT NULL);
  CREATE TABLE rooms (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" TEXT NOT NULL,
    "created_at" TEXT NOT NULL, "updated_at" TEXT NOT NULL);
  CREATE TABLE messages (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "room_id" INTEGER NOT NULL REFERENCES rooms(id),
    "user_id" INTEGER NOT NULL REFERENCES users(id),
    "body" TEXT NOT NULL,
    "created_at" TEXT NOT NULL, "updated_at" TEXT NOT NULL);
  CREATE INDEX index_messages_on_room_id_and_created_at ON messages(room_id, created_at);
  CREATE INDEX index_messages_on_user_id ON messages(user_id);
SQL

rng = Lcg.new(20261222)
db.transaction do
  (1..USERS).each do |i|
    name = SPECIAL_USERS[i] || "#{FIRST[(i - 1) % FIRST.size]} #{LAST[(i * 7) % LAST.size]}"
    db.execute("INSERT INTO users (id, name, created_at, updated_at) VALUES (?, ?, ?, ?)", [i, name, ts(0), ts(0)])
  end
  db.execute("INSERT INTO rooms (id, name, created_at, updated_at) VALUES (1, ?, ?, ?)",
             ["Campfire & Friends <HQ>", ts(0), ts(0)])
  (1..MESSAGES).each do |i|
    db.execute("INSERT INTO messages (id, room_id, user_id, body, created_at, updated_at) VALUES (?, 1, ?, ?, ?, ?)",
               [i, rng.next_int(USERS) + 1, body_for(rng), ts(i), ts(i)])
  end
end
db.execute("ANALYZE")
db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
db.close
size = File.size(PATH)
puts "#{PATH}: #{USERS} users, 1 room, #{MESSAGES} messages, #{(size / 1024.0).round} KB"
