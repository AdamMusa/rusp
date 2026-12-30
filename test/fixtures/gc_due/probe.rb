# The idle-collection rule (Native.rusp_gc_due, lib/rusp/server/native.rb)
# compiled by Spinel on its own: with a live set larger than the room the
# collection policy leaves after it, a collection that just ran is not
# due again; it becomes half due once about half that room has been
# allocated. Prints "ok <name>" or "FAIL <name>: why". Built and run by
# test/gc_due_feature_test.rb.
require_relative "../../../lib/rusp/server/native"

$fails = 0
def check(name, cond, detail = "")
  if cond
    puts "ok #{name}"
  else
    $fails += 1
    puts "FAIL #{name}: #{detail}"
  end
end

# The policy a worker installs: survivors plus 25%, at least 2 MB.
Rusp::Native.rusp_gc_policy(2048, 25, 0) # (a fixed room: the pace off)

# About 16 MB that stays live: four times the room the policy leaves.
keep = [""]
keep.pop
200_000.times { |i| keep << ("k" * 72) + i.to_s }
GC.start

check("not due right after a collection", Rusp::Native.rusp_gc_due(50) == 0)

# Garbage, 1 KB at a time, until the next collection is half due.
n = 0
junk = ""
while Rusp::Native.rusp_gc_due(50) == 0 && n < 100_000
  junk = "g" * 1024
  n += 1
end
check("half due within the room", n < 100_000, "#{n} KB allocated and still not due")
check("half due only after a share of the room", n >= 256, "due after #{n} KB")
puts "allocated #{n} KB before half due (live #{keep.size} strings, last #{junk.size} B)"
exit($fails == 0 ? 0 : 1)
