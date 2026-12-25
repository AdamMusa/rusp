# Facet::Gzip (lib/facet/support/gzip.rb: Facet's own DEFLATE, gzip framing
# and CRC-32) against Ruby's Zlib, which only reads here: a small Spinel
# program compresses every input of a manifest, and Zlib::GzipReader must
# give each input back, byte for byte, with Facet's CRC-32 equal to
# Zlib.crc32. Inputs: empty, one byte, random bytes, highly repetitive,
# 1 MB of HTML, every level 0-9, and a fuzz loop of generated inputs
# (FUZZ_GZIP=n of them, seed FUZZ_SEED). The room-page-like HTML must come
# within 3% of zlib -6's size.
#
#   ruby test/gzip_feature_test.rb
require "minitest/autorun"
require "zlib"
require "stringio"
require "tmpdir"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
SPINEL = ENV["SPINEL"] || File.join(Dir.home, "spinel-src-dl/spinel/spinel")
DIR = Dir.mktmpdir("facet-gzip")
BIN = File.join(ROOT, "build/gzip_tool")
SEED = (ENV["FUZZ_SEED"] || Random.new_seed % 1_000_000).to_i
FUZZ = (ENV["FUZZ_GZIP"] || "300").to_i
Minitest.after_run { FileUtils.rm_rf(DIR) }

src = File.join(DIR, "gzip_tool.rb")
File.write(src, <<~RUBY)
  require_relative #{File.join(ROOT, "lib/facet").dump}
  require_relative #{File.join(ROOT, "lib/facet/support/gzip").dump}
  # manifest lines: level <TAB> input <TAB> output; prints each input's CRC-32
  File.read(ARGV[0].to_s).each_line do |line|
    f = line.chomp.split("\\t")
    next if f.size < 3
    data = File.binread(f[1].to_s)
    File.binwrite(f[2].to_s, Facet::Gzip.compress(data, f[0].to_s.to_i))
    puts Facet::Gzip.crc32(data).to_s
  end
RUBY
sqlite = File.join(ROOT, "build/sqlite/libfacet_sqlite3.a")
system("sh", File.join(ROOT, "vendor/sqlite/build.sh"), out: File::NULL) unless File.exist?(sqlite)
FileUtils.rm_f(BIN)
log = File.join(DIR, "compile.log")
unless system(SPINEL, src, "-o", BIN, "--link", sqlite, out: log, err: log)
  abort "gzip_feature_test: compiling the tool failed:\n" + File.read(log).lines.last(30).join
end

class GzipFeatureTest < Minitest::Test
  def html(bytes)
    rng = Random.new(42)
    out = +"<!DOCTYPE html><html><head><title>Room</title></head><body><div class=\"messages\">\n"
    i = 0
    while out.bytesize < bytes
      i += 1
      out << "<div class=\"message\" id=\"message_#{100_000 + i}\" data-message-id=\"#{100_000 + i}\">" \
             "<span class=\"author\">user#{rng.rand(40)}</span> <time datetime=\"2026-12-24T12:#{format("%02d", i % 60)}:00Z\">12:#{format("%02d", i % 60)}</time>" \
             "<p>#{Array.new(rng.rand(4..20)) { %w[the room message posted campfire coffee lunch deploy release ok thanks].sample(random: rng) }.join(" ")}</p></div>\n"
    end
    out
  end

  # [[name, data, level]] -> checks each, answers the compressed sizes by name
  def run_tool(cases)
    manifest = +""
    cases.each_with_index do |(name, data, level), i|
      File.binwrite(File.join(DIR, "in#{i}"), data)
      manifest << "#{level}\t#{File.join(DIR, "in#{i}")}\t#{File.join(DIR, "out#{i}.gz")}\n"
    end
    File.write(File.join(DIR, "manifest"), manifest)
    crcs = IO.popen([BIN, File.join(DIR, "manifest")], &:read).split("\n")
    assert $?.success?, "gzip tool failed"
    assert_equal cases.size, crcs.size
    sizes = {}
    cases.each_with_index do |(name, data, level), i|
      gz = File.binread(File.join(DIR, "out#{i}.gz"))
      back = Zlib::GzipReader.new(StringIO.new(gz)).read
      assert_equal data.b, back.b, "#{name} (level #{level}, seed #{SEED}) did not round-trip"
      assert_equal Zlib.crc32(data), crcs[i].to_i, "#{name}: CRC-32"
      sizes[name] = gz.bytesize
    end
    sizes
  end

  def test_inputs_every_level
    rng = Random.new(SEED)
    inputs = { "empty" => "", "one byte" => "x", "random" => rng.bytes(100_000), "repetitive" => "ab" * 500_000,
               "zeros" => "\0" * 70_000, "html 1 MB" => html(1_000_000) }
    cases = []
    inputs.each { |name, data| (0..9).each { |level| cases << ["#{name} #{level}", data, level] } }
    run_tool(cases)
  end

  def test_ratio_close_to_zlib
    page = html(414_000)
    sizes = run_tool([["page", page, 6]])
    zlib = Zlib.gzip(page, level: 6).bytesize
    assert sizes["page"] <= zlib * 1.03, "Facet #{sizes["page"]} bytes against zlib -6 #{zlib}"
  end

  def test_fuzz
    rng = Random.new(SEED)
    cases = Array.new(FUZZ) do |i|
      n = [0, 1, 2, 3, 257, 258, 259, rng.rand(70_000), rng.rand(300)].sample(random: rng)
      data = case rng.rand(5)
             when 0 then rng.bytes(n)
             when 1 then Array.new(n) { "ab\n<>"[rng.rand(5)] }.join
             when 2 then (rng.bytes(rng.rand(1..40)) * (n / 2 + 1)).byteslice(0, n)
             when 3 then Array.new(n / 8 + 1) { rng.rand(4) == 0 ? rng.bytes(8) : "abcdefgh" }.join.byteslice(0, n)
             else html(n).byteslice(0, n)
             end
      ["fuzz #{i}", data.to_s, rng.rand(10)]
    end
    run_tool(cases)
  end
end
