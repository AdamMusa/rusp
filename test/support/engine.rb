# frozen_string_literal: true

# Which engine runs an app a suite serves: its compiled binary, or, with
# RUSP_TEST_ENGINE=flux, the same release program as Ruby on Fluxpinel,
# Spinel's interpreter, with nothing compiled (`rusp build --interpreted`).
# script/test's flux tier runs a suite that supports both on Fluxpinel and
# the full tier runs it both ways (test/tiers.rb: engines).
#
#   CMD = RuspTestEngine.command(APP_DIR, BIN)   # [[BIN, BIN]] or [fluxpinel, tmp/rusp/main.rb]
#   Process.spawn(env, *CMD, ...)                # in place of [BIN, BIN]
#   Open3.capture2e(*RuspTestEngine.argv(APP_DIR, BIN), "db:migrate")
#
# Under Fluxpinel the interpreter's settings (its SQLite library, its cache
# of the framework's C) go into this process's environment, so every
# command the suite spawns has them.
require "open3"

module RuspTestEngine
  ROOT = File.expand_path("../..", __dir__)

  def self.flux? = ENV["RUSP_TEST_ENGINE"] == "flux"

  # Should the suite compile its app first? Not under Fluxpinel.
  def self.compile? = !flux?

  # What Process.spawn takes in place of [bin, bin] (dev: the development
  # build's program, for a suite that compiles `rusp build --dev`).
  def self.command(app_dir, bin, dev: false)
    flux? ? program(app_dir, dev) : [[bin, bin]]
  end

  # The program's argv: [bin] or [fluxpinel, tmp/rusp/main.rb].
  def self.argv(app_dir, bin, dev: false)
    flux? ? program(app_dir, dev) : [bin]
  end

  # Writes app_dir's program for Fluxpinel once per process and runs it
  # once (`config`), so Fluxpinel's first compile of the framework's C is
  # not part of a server's boot.
  def self.program(app_dir, dev = false)
    @programs ||= {}
    @programs[[app_dir, dev]] ||= begin
      # (an example's rusp.lock may name another Spinel than the one under
      # test: examples/parity's names 76523c45)
      out, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_SPINEL_UNLOCKED" => "1" }, File.join(ROOT, "bin/rusp"), "build", "--interpreted", *(dev ? ["--dev"] : []), chdir: app_dir)
      abort "rusp build --interpreted failed in #{app_dir}:\n#{out}" unless st.success?
      lines = File.readlines(File.join(app_dir, "tmp/rusp/interpreter.env"), chomp: true)
      lines[2..].each do |l|
        k, v = l.split("=", 2)
        ENV[k] = v unless v.to_s.empty?
      end
      cmd = [lines[0], lines[1]]
      Open3.capture2e({ "RUSP_ENV" => "production", "SECRET_KEY_BASE_DUMMY" => "1" }, *cmd, "config", chdir: app_dir)
      cmd
    end
  end

  # Seconds to wait for a server's port.
  def self.boot_timeout(compiled) = flux? ? compiled * 3 : compiled
end
