# Machine-readable rows for bench/scoreboard.rb. With JSONL=path in the
# environment, a harness appends one JSON object per measured row to that
# file, stamped with the harness, the 1-minute load average at that moment
# and the scoreboard's round (SCOREBOARD_ROUND). Without JSONL nothing is
# written and the harness behaves as before.
require "json"
require "time"

module BenchJSONL
  def self.load1
    `sysctl -n vm.loadavg 2>/dev/null`.delete("{}").split.first.to_f
  end

  def self.emit(harness, row)
    path = ENV["JSONL"].to_s
    return if path.empty?
    head = { "harness" => harness, "load1" => load1, "time" => Time.now.utc.iso8601,
             "round" => ENV["SCOREBOARD_ROUND"].to_s.empty? ? nil : ENV["SCOREBOARD_ROUND"].to_i }
    File.open(path, "a") { |f| f.puts(JSON.generate(head.merge(row.transform_keys(&:to_s)))) }
  end
end
