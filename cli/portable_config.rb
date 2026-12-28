# The rusp command's configuration when the launcher (exe/rusp) runs it:
# nothing about a machine is written into the CLI's files. The launcher sets
# these before it loads cli/rusp.rb:
#
#   RUSP_HOME            the framework (lib/, cli/, vendor/sqlite, ...): the gem's own directory
#   RUSP_DEFAULT_SPINEL  the Spinel to use when neither SPINEL nor rusp.lock picks one ("" for none yet)
#   RUSP_RUNTIME_CACHE   the per-version cache (SQLite): ~/.cache/rusp/<version>
#   RUSP_CLI             the launcher's path (this command runs itself again with it: self_command)
RUSP_HOME = ENV["RUSP_HOME"].to_s
SPINEL = ENV["RUSP_DEFAULT_SPINEL"].to_s
RUSP_CACHE_DIR = ENV["RUSP_RUNTIME_CACHE"].to_s.empty? ? File.join(Dir.home, ".cache", "rusp") : ENV["RUSP_RUNTIME_CACHE"].to_s
RUSP_CLI = ENV["RUSP_CLI"].to_s
RUSP_VERSION = (File.exist?(File.join(RUSP_HOME, "lib/rusp.rb")) ? File.read(File.join(RUSP_HOME, "lib/rusp.rb"))[/^\s*VERSION = "([^"]+)"/, 1] : nil).to_s
