# Side by side with Rails 8.1: examples/rails_parity runs one script of
# everyday ActiveRecord usage (app/models/parity_script.rb: finders,
# chaining, scopes, calculations, Enumerable on a relation, inspect,
# writes, associations, errors, transactions, times, schema defaults,
# notifications), compiled by Spinel and under `rusp
# db:seed`, and each case's result (its inspect, or the error's class and
# message) and its number of SQL statements are compared with what a real
# Rails 8.1 app printed for the same script, models, migrations and seeds
# (test/fixtures/rails_parity/rails.txt; regen.sh there writes it again).
# The differences Rusp keeps, and why, are KNOWN below and in
# docs/data-layer.md ("Side by side with Rails 8.1").
#
#   ruby test/rails_parity_test.rb
#
# Builds the app first when the binary is missing or older than its
# sources (RUSP_SKIP_BUILD=1 to never build).
require "minitest/autorun"
require "open3"
require "tmpdir"

ROOT = File.expand_path("..", __dir__)
APP = File.join(ROOT, "examples/rails_parity")
BIN = File.join(APP, "bin/rails_parity")
RUSP = File.join(ROOT, "bin/rusp")
RAILS_OUT = File.join(ROOT, "test/fixtures/rails_parity/rails.txt")

def stale_binary?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  sources = Dir.glob(File.join(APP, "{app,config,db}/**/*.rb")) + Dir.glob(File.join(ROOT, "lib/**/*.rb")) +
            [File.join(ROOT, "cli/rusp.rb")]
  sources.any? { |f| File.mtime(f) > built }
end

if ENV["RUSP_SKIP_BUILD"] != "1" && stale_binary?
  ok = system(RUSP, "build", chdir: APP, out: File::NULL)
  abort "rusp build failed for examples/rails_parity" unless ok
end

# { label => { res: [lines], sql: [statements] } } of the script's output
# (Rails' query-log comments taken out; transaction statements counted
# apart and not compared: a save that writes one row and nothing else is
# its own statement in Rusp, without BEGIN/COMMIT).
def parse(text)
  cases = {}
  cur = nil
  text.each_line(chomp: true) do |l|
    if l.start_with?("## ")
      cur = { res: [], sql: [], tx: 0 }
      cases[l[3..]] = cur
    elsif cur && l.start_with?("SQL: ")
      s = l[5..].split(" | ").first.to_s.gsub(%r{ /\*application='[^']*'\*/}, "")
      if s.match?(/\A(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/)
        cur[:tx] += 1
      else
        cur[:sql] << s
      end
    elsif cur && cur[:sql].empty? && l != "seeded" && !l.start_with?("done in ")
      cur[:res] << l.gsub(%r{ /\*application='[^']*'\*/}, "")
    end
  end
  cases
end

RAILS = parse(File.read(RAILS_OUT))

DIR = Dir.mktmpdir("rusp-rails-parity")
Minitest.after_run { FileUtils.rm_rf(DIR) }

def run_script(*cmd, chdir:)
  out, st = Open3.capture2e({ "DATABASE_PATH" => File.join(DIR, "#{File.basename(cmd[0])}-#{cmd.size}.sqlite3"),
                              "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "x" * 64 }, *cmd, chdir: chdir)
  raise "#{cmd.join(" ")} failed:\n#{out}" unless st.success?
  parse(out)
end

COMPILED = run_script(BIN, "db:seed", chdir: DIR)
FLUX = run_script(RUSP, "db:seed", "-e", "production", chdir: APP)

class RailsParityTest < Minitest::Test
  # The cases where Rusp answers differently from Rails 8.1, on purpose or
  # for now, and why. A case here must still differ (a fix removes it).
  TIMES = "a datetime column reads as a String in Rusp (\"2026-01-02 03:04:05\"), " \
          "Rails' as an ActiveSupport::TimeWithZone, and Time.zone is not there yet"
  KNOWN = ["time class", "time zone", "Time.zone", "time inspect", "time to_s", "time iso8601", "time iso8601(3)",
           "time as_json", "record as_json time", "time parts", "time strftime", "time to_i", "time plus",
           "time difference", "time compare", "time utc", "time in_time_zone", "time in_time_zone to_s",
           "where time range", "time assign string"].to_h { |l| [l, TIMES] }.freeze

  def compare(rusp, label)
    rails = RAILS.fetch(label)
    got = rusp[label]
    refute_nil got, "#{label}: the script did not reach this case"
    same = rails[:res] == got[:res] && rails[:sql].size == got[:sql].size
    if KNOWN.key?(label)
      refute same, "#{label} now matches Rails: take it out of KNOWN"
    else
      assert_equal rails[:res], got[:res], "#{label}: result"
      assert_equal rails[:sql].size, got[:sql].size,
                   "#{label}: statements\n  Rails: #{rails[:sql].join("\n         ")}\n  Rusp:  #{got[:sql].join("\n         ")}"
    end
  end

  RAILS.each_key.with_index do |label, i|
    name = format("%02d_%s", i + 1, label.gsub(/[^a-z0-9]+/i, "_").downcase)
    define_method("test_compiled_#{name}") { compare(COMPILED, label) }
    define_method("test_rusp_db_seed_#{name}") { compare(FLUX, label) }
  end

  # The message Rails 8.1 gives for a column name on a relation, word for word.
  def test_a_column_on_a_relation_is_rails_no_method_error
    msg = ["=> NoMethodError: undefined method 'title' for an instance of ActiveRecord::Relation"]
    assert_equal msg, RAILS["relation column"][:res]
    assert_equal msg, COMPILED["relation column"][:res]
    assert_equal msg, FLUX["relation column"][:res]
  end
end
