# The configuration of the relocatable rusp command (a release asset,
# compiled with -D RUSP_PORTABLE=true): nothing about the machine it was
# built on is compiled in. The launcher (exe/rusp) sets these before it
# runs the command:
#
#   RUSP_HOME            the framework (lib/, cli/, vendor/sqlite, ...)
#   RUSP_DEFAULT_SPINEL  the Spinel to use when neither SPINEL nor rusp.lock picks one
#   RUSP_RUNTIME_CACHE   the per-version cache (SQLite builds): ~/.cache/rusp/<version>
#   RUSP_CLI             this command's own path (rusp server runs it again)
RUSP_HOME = ENV["RUSP_HOME"].to_s
SPINEL = ENV["RUSP_DEFAULT_SPINEL"].to_s
RUSP_CACHE_DIR = ENV["RUSP_RUNTIME_CACHE"].to_s.empty? ? File.join(ENV["HOME"].to_s, ".cache", "rusp") : ENV["RUSP_RUNTIME_CACHE"].to_s
RUSP_CLI = ENV["RUSP_CLI"].to_s
RUSP_VERSION = (File.exist?(File.join(RUSP_HOME, "lib/rusp.rb")) ? File.read(File.join(RUSP_HOME, "lib/rusp.rb"))[/^\s*VERSION = "([^"]+)"/, 1] : nil).to_s
