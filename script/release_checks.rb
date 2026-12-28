# frozen_string_literal: true

# What every release must hold to (script/release_toolchain.rb and
# script/release_gem.rb run it): its Spinel comes from Rusp's fork,
# github.com/AdamMusa/spinel, at a revision the fork tags rusp-v<version>,
# so the release can always be rebuilt from the same compiler.
#
# RUSP_RELEASE_UNCHECKED=1 skips the check (an offline dry run, the test
# suites, release CI's workflow_dispatch dry runs), with a warning; a
# release from a tag push never sets it.
module ReleaseChecks
  FORK = "https://github.com/AdamMusa/spinel"

  def self.repo_key(url)
    url.strip.sub(%r{/+\z}, "").sub(/\.git\z/, "").downcase
  end

  # Aborts unless SPINEL_VERSION (rev, repo) is the fork at the tag for version.
  def self.spinel_pin!(root, version, script)
    pin = File.read(File.join(root, "SPINEL_VERSION")).lines.map(&:strip)
    rev = pin[0].to_s
    repo = pin[1].to_s
    tag = "rusp-v#{version}"
    if ENV["RUSP_RELEASE_UNCHECKED"] == "1"
      warn "#{script}: warning: RUSP_RELEASE_UNCHECKED=1: not checking that #{repo} tags #{rev[0, 12]} as #{tag}"
      return
    end
    unless repo_key(repo) == repo_key(FORK)
      abort "#{script}: SPINEL_VERSION names #{repo.inspect}; every Rusp release is built on #{FORK}"
    end
    out = IO.popen(["git", "ls-remote", repo, "refs/tags/#{tag}", "refs/tags/#{tag}^{}"], err: File::NULL, &:read).to_s
    shas = out.lines.map { |l| l.split("\t") }
    peeled = shas.find { |_, ref| ref.to_s.strip.end_with?("^{}") } || shas.first
    have = peeled ? peeled[0].to_s : ""
    if have.empty?
      abort "#{script}: #{FORK} has no tag #{tag}; tag the fork's #{rev[0, 12]} as #{tag} first"
    end
    return if have == rev
    abort "#{script}: #{FORK}'s tag #{tag} is #{have[0, 12]}, but SPINEL_VERSION pins #{rev[0, 12]}"
  end
end
