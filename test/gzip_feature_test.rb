# Rusp::Gzip (lib/rusp/support/gzip.rb: Rusp's own DEFLATE, gzip framing
# and CRC-32) against Ruby's Zlib, which only reads here: a small Spinel
# program compresses every input of a manifest, and Zlib::GzipReader must
# give each input back, byte for byte, with Rusp's CRC-32 equal to
# Zlib.crc32. Inputs: empty, one byte, random bytes, highly repetitive,
# 1 MB of HTML, every level 0-9, and a fuzz loop of generated inputs
# (FUZZ_GZIP=n of them, seed FUZZ_SEED). The room-page-like HTML must come
# within 3% of zlib -6's size.
#
# Also PageCache's token holes: a page cut into parts, each deflated on its
# own (Rusp::Gzip.deflate_parts), a token spliced between them as a stored
# block, the CRC-32 combined (Rusp::Gzip.crc32_combine) -- Zlib must read
# the whole back as the parts joined by the token, and crc32_combine must
# equal Zlib.crc32_combine.
#
#   ruby test/gzip_feature_test.rb
require "minitest/autorun"
require "zlib"
require "stringio"
require "tmpdir"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
SPINEL = ENV["SPINEL"] || File.join(Dir.home, "spinel-src-dl/spinel/spinel")
DIR = Dir.mktmpdir("rusp-gzip")
BIN = File.join(ROOT, "build/gzip_tool")
SEED = (ENV["FUZZ_SEED"] || Random.new_seed % 1_000_000).to_i
FUZZ = (ENV["FUZZ_GZIP"] || "300").to_i
Minitest.after_run { FileUtils.rm_rf(DIR) }

src = File.join(DIR, "gzip_tool.rb")
File.write(src, <<~RUBY)
  require_relative #{File.join(ROOT, "lib/rusp").dump}
  require_relative #{File.join(ROOT, "lib/rusp/support/gzip").dump}
  def le(v, n)
    out = "".b
    n.times { |i| out << ((v >> (8 * i)) & 255).chr.b }
    out
  end

  if ARGV[1].to_s == "parts"
    # lines: level <TAB> token file <TAB> output <TAB> part files...
    # (assembled as Rusp::PageEntry#filled_gzip assembles a hit)
    File.read(ARGV[0].to_s).each_line do |line|
      f = line.chomp.split("\\t")
      next if f.size < 4
      level = f[0].to_s.to_i
      tok = File.binread(f[1].to_s)
      segs = [""]
      segs.clear
      k = 3
      while k < f.size
        segs << File.binread(f[k].to_s)
        k += 1
      end
      z = Rusp::Gzip.deflate_parts(segs, level)
      stored = "\\x00".b + le(tok.bytesize, 2) + le(tok.bytesize ^ 0xffff, 2) + tok
      out = "\\x1f\\x8b\\x08\\x00\\x00\\x00\\x00\\x00\\x00\\x03".b
      crc = 0
      total = 0
      i = 0
      while i < z.size
        if i > 0
          out << stored
          crc = Rusp::Gzip.crc32_combine(crc, Rusp::Gzip.crc32(tok), tok.bytesize)
          total += tok.bytesize
        end
        out << z[i]
        crc = i == 0 ? Rusp::Gzip.crc32(segs[0]) : Rusp::Gzip.crc32_combine(crc, Rusp::Gzip.crc32(segs[i]), segs[i].bytesize)
        total += segs[i].bytesize
        i += 1
      end
      # the hit path's CRC: zeros in the holes, then the hole operator
      base = Rusp::Gzip.crc32(segs.join(("\\x00" * tok.bytesize).b))
      op = ""
      after = 0
      j = segs.size - 1
      while j >= 1
        after += segs[j].bytesize
        op = Rusp::Gzip.crc_op_add(op, after)
        after += tok.bytesize
        j -= 1
      end
      fast = segs.size > 1 ? Rusp::Gzip.crc_apply(base, op, tok) : crc
      out << le(crc, 4) << le(total, 4)
      File.binwrite(f[2].to_s, out)
      puts z.size.to_s + " " + crc.to_s + " " + fast.to_s
    end
  elsif ARGV[1].to_s == "combine"
    # lines: crc1 <TAB> crc2 <TAB> len2; prints crc32_combine
    File.read(ARGV[0].to_s).each_line do |line|
      f = line.chomp.split("\\t")
      next if f.size < 3
      puts Rusp::Gzip.crc32_combine(f[0].to_s.to_i, f[1].to_s.to_i, f[2].to_s.to_i).to_s
    end
  else
    # manifest lines: level <TAB> input <TAB> output; prints each input's CRC-32
    File.read(ARGV[0].to_s).each_line do |line|
      f = line.chomp.split("\\t")
      next if f.size < 3
      data = File.binread(f[1].to_s)
      File.binwrite(f[2].to_s, Rusp::Gzip.compress(data, f[0].to_s.to_i))
      puts Rusp::Gzip.crc32(data).to_s
    end
  end
RUBY
sqlite = File.join(ROOT, "build/sqlite/librusp_sqlite3.a")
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
    assert sizes["page"] <= zlib * 1.03, "Rusp #{sizes["page"]} bytes against zlib -6 #{zlib}"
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

  # PageCache's token holes (see the header): spliced parts read back whole.
  def test_parts_with_a_spliced_token
    rng = Random.new(SEED)
    manifest = +""
    want = []
    40.times do |i|
      tok = i.even? ? rng.bytes(43) : Array.new(43) { "AbCd_-019"[rng.rand(9)] }.join
      page = case i % 4
             when 0 then html(rng.rand(1..60_000))
             when 1 then rng.bytes(rng.rand(0..5_000))
             when 2 then "a" * rng.rand(0..100_000)
             else ""
             end
      cuts = Array.new(rng.rand(1..5)) { rng.rand(page.bytesize + 1) }.sort
      segs = []
      prev = 0
      cuts.each { |c| segs << page.byteslice(prev, c - prev); prev = c }
      segs << page.byteslice(prev, page.bytesize - prev)
      segs.each_with_index { |s, j| File.binwrite(File.join(DIR, "p#{i}_#{j}"), s) }
      File.binwrite(File.join(DIR, "t#{i}"), tok)
      level = [0, 1, 6, 9, rng.rand(10)][i % 5]
      manifest << ([level, File.join(DIR, "t#{i}"), File.join(DIR, "parts#{i}.gz")] +
                   segs.each_index.map { |j| File.join(DIR, "p#{i}_#{j}") }).join("\t") << "\n"
      want << segs.join(tok.b).b
    end
    File.write(File.join(DIR, "parts_manifest"), manifest)
    out = IO.popen([BIN, File.join(DIR, "parts_manifest"), "parts"], &:read).split("\n")
    assert $?.success?, "gzip tool (parts) failed"
    assert_equal want.size, out.size
    out.each_with_index do |line, i|
      _, crc, fast = line.split.map(&:to_i)
      assert_equal Zlib.crc32(want[i]), crc, "case #{i}: combined CRC"
      assert_equal crc, fast, "case #{i}: the hole operator's CRC"
    end
    want.each_with_index do |w, i|
      gz = File.binread(File.join(DIR, "parts#{i}.gz"))
      assert_equal w, Zlib::GzipReader.new(StringIO.new(gz)).read.b, "case #{i} (seed #{SEED})"
    end
  end

  def test_crc32_combine_matches_zlib
    rng = Random.new(SEED)
    rows = Array.new(200) { [rng.rand(1 << 32), rng.rand(1 << 32), [0, 1, 43, rng.rand(1 << 20), rng.rand(1 << 31)].sample(random: rng)] }
    File.write(File.join(DIR, "combine"), rows.map { |r| r.join("\t") }.join("\n") + "\n")
    out = IO.popen([BIN, File.join(DIR, "combine"), "combine"], &:read).split("\n").map(&:to_i)
    assert $?.success?
    assert_equal rows.map { |a, b, n| Zlib.crc32_combine(a, b, n) }, out
  end
end
