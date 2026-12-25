# Where the competitor implementations live.
#
# The C, Go, Rust, Bun, Node and Phoenix servers the harnesses compare Rusp
# against are not part of the repository (.gitignore lists them): they are
# kept in the main checkout's bench/ directory only. A worktree, or any other
# checkout without them, finds them there through git's common directory.
# RUSP_BENCH_RIVALS=/path/to/a/checkout overrides the lookup.
require "open3"

module BenchRivals
  PROBE = "bench/page-rust"

  # The checkout whose bench/ holds the competitor directories.
  def self.root(root)
    env = ENV["RUSP_BENCH_RIVALS"].to_s
    return File.expand_path(env) unless env.empty?
    return root if File.directory?(File.join(root, PROBE))
    common, status = Open3.capture2("git", "-C", root, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if status.success?
      main = File.dirname(common.strip)
      return main if File.directory?(File.join(main, PROBE))
    end
    root
  end
end
