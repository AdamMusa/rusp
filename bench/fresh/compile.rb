# bench/fresh compile-time row: for each server, a cold build of the app
# (its own build output removed, fetched/precompiled dependencies kept) and
# a rebuild after a one-line change (a comment appended to its main source
# file), ROUNDS times (default 3). Run under the shared build lock:
#
#   lockf -k $LOCK ruby bench/fresh/compile.rb
#   ONLY=Rusp,Rust ROUNDS=1 lockf -k $LOCK ruby bench/fresh/compile.rb
#
# Every build runs with two parallel jobs (the machine's rule for builds:
# RUSP_BUILD_JOBS=2, CARGO_BUILD_JOBS=2, go -p=2, two BEAM schedulers), so
# the languages are compared on the same two cores. Appends
# {"metric":"compile",...} lines to bench/fresh/results.jsonl.
require "json"
require "fileutils"

ROOT = File.expand_path("../..", __dir__)
FRESH = __dir__
OUT = ENV["RESULTS_JSONL"] || File.join(FRESH, "results.jsonl")
ROUNDS = (ENV["ROUNDS"] || "3").to_i
ONLY = (ENV["ONLY"] || "").split(",").map(&:strip).reject(&:empty?)
APP = File.join(FRESH, "app")
JOBS_ENV = {
  "RUSP_BUILD_JOBS" => "2", "CARGO_BUILD_JOBS" => "2", "GOFLAGS" => "-p=2", "MAKEFLAGS" => "-j2",
  "ELIXIR_ERL_OPTIONS" => "+S 2:2", "MIX_ENV" => "prod",
  "SPINEL" => ENV["SPINEL"] || File.expand_path("~/.cache/rusp/spinel/49eda357b1223176e7530e19022630acba813dc0/spinel"),
}.freeze

targets = [{ name: "Rusp", dir: APP, build: ["bin/rusp", "build"], clean: ["rm", "-rf", "bin/app", "build"],
             edit: "app/controllers/items_controller.rb" }]
Dir[File.join(FRESH, "rivals/*/server.json")].sort.each do |f|
  j = JSON.parse(File.read(f))
  next unless j["build"] && j["edit"] && j["runnable"] != false
  targets << { name: j["name"], dir: File.dirname(f), build: j["build"], clean: j["clean"], edit: j["edit"], comment: j["comment"] }
end
targets.select! { |t| ONLY.any? { |o| o.casecmp?(t[:name]) } } unless ONLY.empty?

def comment_for(t)
  return t[:comment] if t[:comment]
  case File.extname(t[:edit])
  when ".rb", ".ex", ".exs", ".py" then "#"
  else "//"
  end
end

def timed(t, cmd)
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  ok = system(JOBS_ENV, *cmd, chdir: t[:dir], out: File::NULL, err: File::NULL)
  [ok, Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0]
end

commit = `git -C #{ROOT} rev-parse --short HEAD`.strip
load = -> { `sysctl -n vm.loadavg`.strip.delete("{}").split.map(&:to_f) }
targets.each do |t|
  ROUNDS.times do |r|
    la0 = load.call
    system(JOBS_ENV, *t[:clean], chdir: t[:dir]) if t[:clean]
    ok1, cold = timed(t, t[:build])
    path = File.join(t[:dir], t[:edit])
    orig = File.binread(path)
    File.binwrite(path, orig + (orig.end_with?("\n") ? "" : "\n") + "#{comment_for(t)} bench edit #{r} #{Time.now.to_f}\n")
    begin
      ok2, incr = timed(t, t[:build])
    ensure
      File.binwrite(path, orig)
    end
    timed(t, t[:build]) if r == ROUNDS - 1 # leave the build of the unchanged source (untimed)
    rec = { metric: "compile", server: t[:name], commit: commit, round: r, cold_s: ok1 ? cold.round(3) : nil,
            incr_s: ok2 ? incr.round(3) : nil, load_before: la0, load_after: load.call }
    File.open(OUT, "a") { |f| f.puts(JSON.generate(rec)) }
    $stderr.puts format("%-8s round %d  cold %s  one-line change %s", t[:name], r,
                        ok1 ? format("%.2f s", cold) : "FAILED", ok2 ? format("%.2f s", incr) : "FAILED")
  end
end
