# frozen_string_literal: true

# Temporary directories with the same name on every run of a suite, so an
# app a test generates and builds sits at the same path each time and its
# build comes from the test build cache (test/support/spinel_cache.rb: a
# binary holds its source paths, so a build in a new random directory is a
# new build). script/test loads this file into each suite's process
# (RUBYOPT=-r...) with RUSP_TEST_WORK set to a short directory of its own.
#
# Dir.mktmpdir(prefix) gives <RUSP_TEST_WORK>/<prefix><test><n>: the test
# method that asks (a short digest of its name; "0" at load time) and a
# count per test and prefix, so the order minitest picks changes nothing.
# The directory is emptied first. Child processes do not get this (the -r
# is taken back out of RUBYOPT): a command the suite runs keeps random
# directories of its own.
require "tmpdir"
require "fileutils"
require "digest"

module RuspStableTmp
  @counts = Hash.new(0)

  def self.path(prefix, suffix)
    base = ENV["RUSP_TEST_WORK"].to_s
    label = caller_locations.map(&:label).find { |l| l.to_s.match?(/(\A|\s)test_\w/) }
    test = label ? Digest::SHA256.hexdigest(label.to_s.split.last)[0, 6] : "0"
    n = (@counts[[test, prefix]] += 1)
    File.join(base, "#{prefix}#{test}#{n}#{suffix}")
  end

  def mktmpdir(prefix_suffix = nil, *rest, **opts)
    return super if ENV["RUSP_TEST_WORK"].to_s.empty? || !rest.empty? || !opts.empty?

    prefix, suffix = prefix_suffix.is_a?(Array) ? prefix_suffix : [prefix_suffix || "d", ""]
    dir = RuspStableTmp.path(prefix.to_s, suffix.to_s)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(dir, mode: 0o700)
    return dir unless block_given?

    begin
      yield dir.dup
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
Dir.singleton_class.prepend(RuspStableTmp)
ENV["RUBYOPT"] = ENV["RUBYOPT"].to_s.split.reject { |o| o.include?("stable_tmp") }.join(" ")
