# Copies the room-page database (bench/page/campfire.sqlite3, made by
# seed.rb) into a PostgreSQL or MySQL server, for the server variants of
# the page benchmark (bench/page_run.rb -db postgresql|mysql). Same rows,
# same text: timestamps stay the `YYYY-MM-DD HH:MM:SS` strings SPEC.md
# describes (TEXT columns), so every server renders byte-identical pages.
#
#   ruby bench/page/load_server.rb postgresql   # psql on PATH or PG_BIN; PGHOST/PGPORT/PGUSER/PGPASSWORD; database campfire
#   ruby bench/page/load_server.rb mysql        # mysql on PATH or MYSQL_BIN; MYSQL_HOST/MYSQL_PORT/MYSQL_USER/MYSQL_PWD
#
# Needs CRuby with the sqlite3 gem (as seed.rb).
require "sqlite3"
require "open3"

kind = ARGV.first.to_s
abort "usage: ruby bench/page/load_server.rb postgresql|mysql" unless %w[postgresql mysql].include?(kind)
src = ENV["PAGE_DB"] || File.expand_path("campfire.sqlite3", __dir__)
abort "#{src} missing: run ruby bench/page/seed.rb first" unless File.exist?(src)
db = SQLite3::Database.new(src, readonly: true)

def lit(v)
  return "NULL" if v.nil?
  return v.to_s if v.is_a?(Integer)
  "'" + v.to_s.gsub("'", "''") + "'"
end

pk = kind == "postgresql" ? "bigint PRIMARY KEY" : "bigint NOT NULL PRIMARY KEY"
txt = kind == "postgresql" ? "text" : "varchar(255)"
body = kind == "postgresql" ? "text" : "text"
sql = +""
sql << "DROP TABLE IF EXISTS messages;\nDROP TABLE IF EXISTS rooms;\nDROP TABLE IF EXISTS users;\n"
sql << "CREATE TABLE users (id #{pk}, name #{txt} NOT NULL, created_at #{txt} NOT NULL, updated_at #{txt} NOT NULL);\n"
sql << "CREATE TABLE rooms (id #{pk}, name #{txt} NOT NULL, created_at #{txt} NOT NULL, updated_at #{txt} NOT NULL);\n"
sql << "CREATE TABLE messages (id #{pk}, room_id bigint NOT NULL REFERENCES rooms(id), user_id bigint NOT NULL REFERENCES users(id), " \
       "body #{body} NOT NULL, created_at #{txt} NOT NULL, updated_at #{txt} NOT NULL);\n"
%w[users rooms messages].each do |t|
  cols = db.execute("PRAGMA table_info(#{t})").map { |r| r[1] }
  db.execute("SELECT #{cols.join(", ")} FROM #{t} ORDER BY id").each_slice(500) do |rows|
    sql << "INSERT INTO #{t} (#{cols.join(", ")}) VALUES " << rows.map { |r| "(" + r.map { |v| lit(v) }.join(", ") + ")" }.join(",\n") << ";\n"
  end
end
sql << "CREATE INDEX index_messages_on_room_id_and_created_at ON messages (room_id, created_at);\n"
sql << "CREATE INDEX index_messages_on_user_id ON messages (user_id);\n"
sql << (kind == "postgresql" ? "ANALYZE;\n" : "ANALYZE TABLE users, rooms, messages;\n")

def bin(dir_env, name)
  d = ENV[dir_env].to_s
  d.empty? ? name : File.join(d, name)
end

if kind == "postgresql"
  dbname = ENV["PAGE_PG_DATABASE"] || "campfire"
  admin = [bin("PG_BIN", "psql"), "-v", "ON_ERROR_STOP=1", "-q", "-d", "postgres", "-c"]
  system(*admin, "DROP DATABASE IF EXISTS #{dbname}") or abort "psql failed"
  system(*admin, "CREATE DATABASE #{dbname} ENCODING 'UTF8' TEMPLATE template0") or abort "psql failed"
  out, st = Open3.capture2e(bin("PG_BIN", "psql"), "-v", "ON_ERROR_STOP=1", "-q", "-d", dbname, stdin_data: sql)
else
  dbname = ENV["PAGE_MYSQL_DATABASE"] || "campfire"
  args = [bin("MYSQL_BIN", "mysql"), "--no-defaults", "-h", ENV["MYSQL_HOST"] || "127.0.0.1", "-P", ENV["MYSQL_PORT"] || "3306",
          "-u", ENV["MYSQL_USER"] || "root"]
  system(*args, "-e", "DROP DATABASE IF EXISTS #{dbname}; CREATE DATABASE #{dbname} CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci") or abort "mysql failed"
  out, st = Open3.capture2e(*args, dbname, stdin_data: "SET NAMES utf8mb4;\n" + sql)
end
abort out unless st.success?
puts "loaded #{src} into #{kind} database #{dbname}"
