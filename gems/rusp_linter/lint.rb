# `rusp lint [--fix] [--format] [--json] [PATH...]`: the rusp_linter gem's command,
# run by Ruby in the app's folder (the rusp command execs it). Prints
# FILE:LINE: RULE: message for each finding (rules.rb), then a count; exits
# 1 when there is an error. --fix applies the safe mechanical fixes first;
# --format writes the app's Ruby and views in the omakase style first (what
# the editor's Format Document does: rusp_lsp's formatter).
require_relative "rules"
require "json"

fix = false
format = false
json = false
paths = []
ARGV.each do |a|
  case a
  when "--fix" then fix = true
  when "--format" then format = true
  when "--json" then json = true
  when "-h", "--help"
    puts "usage: rusp lint [--fix] [--format] [--json] [PATH...]   (rules: docs/tooling.md, Lint)"
    exit 0
  else
    abort "rusp lint: unknown option #{a} (rusp lint --help)" if a.start_with?("-")
    paths << a.delete_prefix("./")
  end
end

root = Dir.pwd
fixed = fix ? RuspLint.fix(root, paths) : []
fixed += RuspLint.format(root, paths) if format
found = RuspLint.lint(root, paths)
errors = found.count { |f| f.severity == "error" }
if json
  puts JSON.pretty_generate({ "fixed" => fixed, "findings" => found.map(&:to_h) })
else
  fixed.each { |f| puts "fixed  #{f}" }
  found.each { |f| puts "#{f.file}:#{f.line}: #{f.rule}: #{f.message}#{f.severity == "warning" ? " (warning)" : ""}" }
  warnings = found.length - errors
  puts found.empty? ? "rusp lint: no problems" : "rusp lint: #{errors} error#{errors == 1 ? "" : "s"}, #{warnings} warning#{warnings == 1 ? "" : "s"}"
end
exit(errors > 0 ? 1 : 0)
