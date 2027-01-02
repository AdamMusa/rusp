# Fuzzer for the image codec (lib/rusp/storage/image.rb: the PNG, JPEG, GIF
# and WebP decoders, resize, the four encoders), which runs on uploaded
# files. Its C is extracted and compiled on its own with AddressSanitizer and
# UBSan -- stack checks included, no Spinel runtime in the way -- and driven
# by test/fuzz/image_harness.c: a mutation loop over seeds (the fixtures in
# test/fixtures/images, PNGs of every colour type, depth and interlace, each
# re-encoded by the codec in every output format) with random target boxes.
# Crafted decompression bombs must fail or finish fast (the per-call memory
# budget, the stop at exhausted JPEG scans).
#
#   ruby test/fuzz/image.rb                                  # 200000 inputs
#   FUZZ_IMAGE_ITERS=5000000 FUZZ_SEED=7 ruby test/fuzz/image.rb
require "zlib"
require "fileutils"

ROOT = File.expand_path("../..", __dir__)
DIR = File.join(ROOT, "build/fuzz/image")
ITERS = (ENV["FUZZ_IMAGE_ITERS"] || 200_000).to_i
SEED = (ENV["FUZZ_SEED"] || rand(1 << 30)).to_i
# (under ASan a budgeted 400 MB allocation alone takes seconds to zero: an
# optimized build decodes the slowest inputs found so far in 0.2 s)
SLOW_MS = (ENV["FUZZ_IMAGE_SLOW_MS"] || 10_000).to_i
$stdout.sync = true
FileUtils.mkdir_p(File.join(DIR, "seeds"))
FileUtils.rm_f(Dir.glob(File.join(DIR, "seeds/*")))

# The codec's C as Spinel compiles it: the heredoc's indentation removed and
# its doubled backslashes undone.
src = File.read(File.join(ROOT, "lib/rusp/storage/image.rb"))
c = src[/ffi_source <<[~-]C\n(.*?)\n    C\n/m, 1] or abort("image fuzz: no C fragment in image.rb")
File.write(File.join(DIR, "imgc.c"), "int sp_ffi_bin_len;\n" + c.gsub(/^      /, "").gsub("\\\\", "\\"))
FileUtils.cp(File.join(__dir__, "image_harness.c"), DIR)

# ---- seeds --------------------------------------------------------------------------

Dir.glob(File.join(ROOT, "test/fixtures/images/*")).each { |f| FileUtils.cp(f, File.join(DIR, "seeds")) }

def chunk(type, data)
  [data.bytesize].pack("N") + type.b + data.b + [Zlib.crc32(type.b + data.b)].pack("N")
end

def png(w, h, ctype, depth, interlace)
  channels = { 0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4 }[ctype]
  bits = channels * depth
  passes = interlace == 1 ? [[0, 0, 8, 8], [4, 0, 8, 8], [0, 4, 4, 8], [2, 0, 4, 4], [0, 2, 2, 4], [1, 0, 2, 2], [0, 1, 1, 2]] : [[0, 0, 1, 1]]
  rows = "".b
  passes.each do |xs, ys, xd, yd|
    pw = w > xs ? (w - xs + xd - 1) / xd : 0
    ph = h > ys ? (h - ys + yd - 1) / yd : 0
    next if pw.zero? || ph.zero?
    rb = (pw * bits + 7) / 8
    ph.times { |y| rows << (y % 5).chr << Array.new(rb) { |i| (i * 7 + y * 3) & 255 }.pack("C*") }
  end
  d = "\x89PNG\r\n\x1a\n".b + chunk("IHDR", [w, h, depth, ctype, 0, 0, interlace].pack("NNCCCCC"))
  d << chunk("PLTE", (0...256).map { |i| [i, 255 - i, i / 2].pack("CCC") }.join) if ctype == 3
  trns = { 3 => "\x00\x80", 0 => "\x00\x05", 2 => "\x00\x01\x00\x02\x00\x03" }[ctype]
  d << chunk("tRNS", trns.b) if trns
  d << chunk("IDAT", Zlib::Deflate.deflate(rows)) << chunk("IEND", "")
end

{ 0 => [1, 2, 4, 8, 16], 2 => [8, 16], 3 => [1, 2, 4, 8], 4 => [8, 16], 6 => [8, 16] }.each do |ct, depths|
  depths.each { |dp| [0, 1].each { |il| File.binwrite(File.join(DIR, "seeds/g_#{ct}_#{dp}_#{il}.png"), png(13, 9, ct, dp, il)) } }
end

# Bombs. A PNG of 16384 x 3051 RGBA pixels at 16 bits, all zero: 389 KB that
# inflate to 400 MB (plus a 200 MB image) -- it used to peak at 577 MB, 1.3 GB
# with a large target box.
def bomb_png
  w = 16_384
  h = 3051
  z = Zlib::Deflate.new(9)
  idat = "".b
  row = "\x00".b * (1 + w * 8)
  h.times { idat << z.deflate(row) }
  idat << z.finish
  "\x89PNG\r\n\x1a\n".b + chunk("IHDR", [w, h, 16, 6, 0, 0, 0].pack("NNCCCCC")) + chunk("IDAT", idat) + chunk("IEND", "")
end

def seg(marker, data)
  "\xFF".b + marker.chr.b + [data.bytesize + 2].pack("n") + data.b
end

# A 4 KB progressive JPEG of 16384 x 3048 pixels with 300 empty DC scans:
# every scan decoded every block from padding (15 s of CPU).
def bomb_jpeg
  j = "\xFF\xD8".b
  j << seg(0xDB, "\x00".b + ("\x01".b * 64))
  j << seg(0xC4, "\x00\x01".b + ("\x00".b * 15) + "\x00".b)
  j << seg(0xC2, [8, 3048, 16_384, 3].pack("CnnC") + [1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0].pack("C*"))
  300.times { j << seg(0xDA, [3, 1, 0, 2, 0, 3, 0, 0, 0, 0].pack("C*")) }
  j << "\xFF\xD9".b
end

File.binwrite(File.join(DIR, "seeds/bomb16.png"), bomb_png)
File.binwrite(File.join(DIR, "seeds/bombprog.jpg"), bomb_jpeg)

# ---- build and run ---------------------------------------------------------------------

Dir.chdir(DIR)
cc = ENV["CC"] || "cc"
flags = %w[-O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=undefined]
system(cc, *flags, "image_harness.c", "-o", "image_harness") || abort("image fuzz: compiling the harness failed")
env = { "ASAN_OPTIONS" => "detect_leaks=0:abort_on_error=1" }
puts "image fuzz: seed #{SEED}, #{ITERS} inputs, ASan+UBSan"
%w[seeds/bomb16.png seeds/bombprog.jpg].each do |b|
  t = Time.now
  ok = system(env, "./image_harness", "0", "1", SLOW_MS.to_s, b, out: File::NULL, err: File::NULL)
  dt = Time.now - t
  abort "image fuzz: #{b} crashed the codec" unless ok
  abort "image fuzz: #{b} took #{dt.round(1)} s (a decompression bomb)" if dt > 10
  puts "  #{File.basename(b)} (#{File.size(b)} bytes): #{dt.round(2)} s"
end
log = File.join(DIR, "fuzz.log")
ok = system(env, "./image_harness", ITERS.to_s, SEED.to_s, SLOW_MS.to_s, *Dir.glob("seeds/*").sort, out: log, err: log)
lines = File.read(log).lines
puts lines.last(2).map { |l| "  " + l }.join
bad = lines.grep(/ERROR|runtime error|slow input|SUMMARY/)
unless ok && bad.empty?
  puts bad.first(12).join
  abort "image fuzz FAILED (seed #{SEED}); see #{log}"
end
puts "image fuzz: no failures (seed #{SEED})"
