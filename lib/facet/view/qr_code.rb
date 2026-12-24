# Facet::QRCode -- QR codes (ISO/IEC 18004) as SVG, in Ruby: byte mode,
# error correction level M, versions 1-40, the mask with the lowest
# penalty. Used by the two-factor setup page of `facet generate
# authentication` (an otpauth:// URI) and by `qr_code_svg` in views.
#
#   <%== qr_code_svg(@uri, size: 200) %>
#   Facet::QRCode.svg("https://example.com")       # an <svg> String
#   Facet::QRCode.encode("text").modules           # Array of rows of booleans
module Facet
  class QRCode
    # Error-correction codewords per block and number of blocks, level M,
    # by version (index 0 unused).
    ECC_PER_BLOCK = [0, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26, 26, 28, 28,
                     28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28]
    BLOCKS = [0, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10, 10, 11, 13, 14, 16, 17, 17, 18, 20, 21, 23, 25, 26, 28,
              29, 31, 33, 35, 37, 38, 40, 43, 45, 47, 49]
    ECL_BITS = 0 # level M in the format information

    attr_reader :version, :size, :mask

    #: (String, ?Integer) -> Facet::QRCode
    def self.encode(text, mask = -1)
      QRCode.new(text.b, mask)
    end

    # An SVG drawing of the code: `size` CSS pixels square, a 4-module
    # quiet zone, one <path> of dark modules.
    #: (String, ?size: Integer, ?dark: String, ?light: String) -> String
    def self.svg(text, size: 200, dark: "#000", light: "#fff")
      QRCode.encode(text).to_svg(size: size, dark: dark, light: light)
    end

    #: (String, Integer) -> void
    def initialize(data, mask)
      @version = 0
      v = 1
      while v <= 40
        if data.bytesize * 8 + 4 + QRCode.count_bits(v) <= QRCode.data_codewords(v) * 8
          @version = v
          break
        end
        v += 1
      end
      raise ArgumentError, "data too long for a QR code" if @version == 0
      @size = @version * 4 + 17
      @modules = Array.new(@size * @size, false)
      @function = Array.new(@size * @size, false)
      draw_function_patterns
      codewords = add_ecc(encode_data(data))
      draw_codewords(codewords)
      @mask = mask
      if mask < 0
        best = 0
        min = -1
        8.times do |m|
          apply_mask(m)
          draw_format_bits(m)
          p = penalty
          if min < 0 || p < min
            min = p
            best = m
          end
          apply_mask(m) # undo (XOR)
        end
        @mask = best
      end
      apply_mask(@mask)
      draw_format_bits(@mask)
    end

    # Rows of booleans (true = dark), without the quiet zone.
    #: () -> Array[Array[bool]]
    def modules
      rows = []
      @size.times do |y|
        row = []
        @size.times { |x| row << @modules[y * @size + x] }
        rows << row
      end
      rows
    end

    #: (Integer, Integer) -> bool
    def dark?(x, y)
      @modules[y * @size + x]
    end

    #: (?size: Integer, ?dark: String, ?light: String) -> String
    def to_svg(size: 200, dark: "#000", light: "#fff")
      n = @size + 8
      d = +""
      @size.times do |y|
        @size.times do |x|
          d << "M#{x + 4},#{y + 4}h1v1h-1z" if @modules[y * @size + x]
        end
      end
      "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 #{n} #{n}\" width=\"#{size}\" height=\"#{size}\" " \
        "shape-rendering=\"crispEdges\" role=\"img\" aria-label=\"QR code\">" \
        "<rect width=\"#{n}\" height=\"#{n}\" fill=\"#{Facet.escape_html(light)}\"/>" \
        "<path d=\"#{d}\" fill=\"#{Facet.escape_html(dark)}\"/></svg>"
    end

    # ---- capacity ---------------------------------------------------------

    #: (Integer) -> Integer
    def self.count_bits(version)
      version <= 9 ? 8 : 16
    end

    #: (Integer) -> Integer
    def self.raw_modules(ver)
      result = (16 * ver + 128) * ver + 64
      if ver >= 2
        num_align = ver / 7 + 2
        result -= (25 * num_align - 10) * num_align - 55
        result -= 36 if ver >= 7
      end
      result
    end

    #: (Integer) -> Integer
    def self.data_codewords(ver)
      QRCode.raw_modules(ver) / 8 - ECC_PER_BLOCK[ver] * BLOCKS[ver]
    end

    #: (Integer) -> Array[Integer]
    def self.alignment_positions(ver)
      return [0].first(0) if ver == 1
      num = ver / 7 + 2
      step = ver == 32 ? 26 : ((ver * 4 + num * 2 + 1) / (num * 2 - 2)) * 2
      result = [6]
      pos = ver * 4 + 10
      tail = []
      (num - 1).times do
        tail.unshift(pos)
        pos -= step
      end
      result + tail
    end

    private

    #: (Integer, Integer, bool) -> void
    def set_function(x, y, dark)
      @modules[y * @size + x] = dark
      @function[y * @size + x] = true
    end

    def draw_function_patterns
      @size.times do |i|
        set_function(6, i, i.even?)
        set_function(i, 6, i.even?)
      end
      draw_finder(3, 3)
      draw_finder(@size - 4, 3)
      draw_finder(3, @size - 4)
      pos = QRCode.alignment_positions(@version)
      n = pos.size
      n.times do |i|
        n.times do |j|
          next if (i == 0 && j == 0) || (i == 0 && j == n - 1) || (i == n - 1 && j == 0)
          draw_alignment(pos[i], pos[j])
        end
      end
      draw_format_bits(0) # reserve the areas; redrawn with the real mask
      draw_version
    end

    #: (Integer, Integer) -> void
    def draw_finder(x, y)
      dy = -4
      while dy <= 4
        dx = -4
        while dx <= 4
          xx = x + dx
          yy = y + dy
          if xx >= 0 && xx < @size && yy >= 0 && yy < @size
            dist = [dx.abs, dy.abs].max
            set_function(xx, yy, dist != 2 && dist != 4)
          end
          dx += 1
        end
        dy += 1
      end
    end

    #: (Integer, Integer) -> void
    def draw_alignment(x, y)
      dy = -2
      while dy <= 2
        dx = -2
        while dx <= 2
          set_function(x + dx, y + dy, [dx.abs, dy.abs].max != 1)
          dx += 1
        end
        dy += 1
      end
    end

    #: (Integer) -> void
    def draw_format_bits(mask)
      data = (ECL_BITS << 3) | mask
      rem = data
      10.times { rem = (rem << 1) ^ ((rem >> 9) * 0x537) }
      bits = ((data << 10) | rem) ^ 0x5412
      6.times { |i| set_function(8, i, QRCode.bit(bits, i)) }
      set_function(8, 7, QRCode.bit(bits, 6))
      set_function(8, 8, QRCode.bit(bits, 7))
      set_function(7, 8, QRCode.bit(bits, 8))
      (9...15).each { |i| set_function(14 - i, 8, QRCode.bit(bits, i)) }
      8.times { |i| set_function(@size - 1 - i, 8, QRCode.bit(bits, i)) }
      (8...15).each { |i| set_function(8, @size - 15 + i, QRCode.bit(bits, i)) }
      set_function(8, @size - 8, true)
    end

    def draw_version
      return if @version < 7
      rem = @version
      12.times { rem = (rem << 1) ^ ((rem >> 11) * 0x1F25) }
      bits = (@version << 12) | rem
      18.times do |i|
        bt = QRCode.bit(bits, i)
        a = @size - 11 + i % 3
        b = i / 3
        set_function(a, b, bt)
        set_function(b, a, bt)
      end
    end

    #: (Integer, Integer) -> bool
    def self.bit(x, i)
      ((x >> i) & 1) != 0
    end

    # Mode indicator, count, bytes, terminator and padding -> data codewords.
    #: (String) -> Array[Integer]
    def encode_data(data)
      bits = [0]
      bits.pop
      QRCode.append_bits(bits, 4, 4) # byte mode
      QRCode.append_bits(bits, data.bytesize, QRCode.count_bits(@version))
      data.each_byte { |b| QRCode.append_bits(bits, b, 8) }
      cap = QRCode.data_codewords(@version) * 8
      QRCode.append_bits(bits, 0, [4, cap - bits.size].min)
      QRCode.append_bits(bits, 0, (8 - bits.size % 8) % 8)
      pad = 0xEC
      while bits.size < cap
        QRCode.append_bits(bits, pad, 8)
        pad = pad == 0xEC ? 0x11 : 0xEC
      end
      out = []
      i = 0
      while i < bits.size
        v = 0
        8.times { |j| v = (v << 1) | bits[i + j] }
        out << v
        i += 8
      end
      out
    end

    #: (Array[Integer], Integer, Integer) -> void
    def self.append_bits(bits, val, len)
      i = len - 1
      while i >= 0
        bits << ((val >> i) & 1)
        i -= 1
      end
    end

    # Splits into blocks, adds Reed-Solomon codewords, interleaves.
    #: (Array[Integer]) -> Array[Integer]
    def add_ecc(data)
      nblocks = BLOCKS[@version]
      ecc_len = ECC_PER_BLOCK[@version]
      raw = QRCode.raw_modules(@version) / 8
      short_blocks = nblocks - raw % nblocks
      short_len = raw / nblocks
      divisor = QRCode.rs_divisor(ecc_len)
      blocks = []
      k = 0
      nblocks.times do |i|
        n = short_len - ecc_len + (i < short_blocks ? 0 : 1)
        dat = data[k, n].to_a
        k += n
        ecc = QRCode.rs_remainder(dat, divisor)
        dat << 0 if i < short_blocks # placeholder, skipped when interleaving
        blocks << (dat + ecc)
      end
      result = []
      (short_len + 1).times do |i|
        blocks.each_with_index do |blk, j|
          next if i == short_len - ecc_len && j < short_blocks
          result << blk[i]
        end
      end
      result
    end

    #: (Integer) -> Array[Integer]
    def self.rs_divisor(degree)
      result = Array.new(degree, 0)
      result[degree - 1] = 1
      root = 1
      degree.times do
        degree.times do |j|
          result[j] = QRCode.gf_mul(result[j], root)
          result[j] ^= result[j + 1] if j + 1 < degree
        end
        root = QRCode.gf_mul(root, 0x02)
      end
      result
    end

    #: (Array[Integer], Array[Integer]) -> Array[Integer]
    def self.rs_remainder(data, divisor)
      result = Array.new(divisor.size, 0)
      data.each do |b|
        factor = b ^ result[0]
        result.shift
        result << 0
        divisor.each_with_index { |d, i| result[i] ^= QRCode.gf_mul(d, factor) }
      end
      result
    end

    #: (Integer, Integer) -> Integer
    def self.gf_mul(x, y)
      z = 0
      i = 7
      while i >= 0
        z = (z << 1) ^ ((z >> 7) * 0x11D)
        z ^= ((y >> i) & 1) * x
        i -= 1
      end
      z & 0xff
    end

    # The zig-zag placement of the codeword bits.
    #: (Array[Integer]) -> void
    def draw_codewords(data)
      i = 0
      total = data.size * 8
      right = @size - 1
      while right >= 1
        right = 5 if right == 6
        @size.times do |vert|
          2.times do |j|
            x = right - j
            upward = ((right + 1) & 2) == 0
            y = upward ? @size - 1 - vert : vert
            idx = y * @size + x
            if !@function[idx] && i < total
              @modules[idx] = QRCode.bit(data[i >> 3], 7 - (i & 7))
              i += 1
            end
          end
        end
        right -= 2
      end
    end

    #: (Integer) -> void
    def apply_mask(mask)
      @size.times do |y|
        @size.times do |x|
          idx = y * @size + x
          next if @function[idx]
          invert = case mask
                   when 0 then (x + y) % 2 == 0
                   when 1 then y % 2 == 0
                   when 2 then x % 3 == 0
                   when 3 then (x + y) % 3 == 0
                   when 4 then (x / 3 + y / 2) % 2 == 0
                   when 5 then x * y % 2 + x * y % 3 == 0
                   when 6 then (x * y % 2 + x * y % 3) % 2 == 0
                   else ((x + y) % 2 + x * y % 3) % 2 == 0
                   end
          @modules[idx] = !@modules[idx] if invert
        end
      end
    end

    # The four penalty rules of the standard.
    #: () -> Integer
    def penalty
      result = 0
      2.times do |dir|
        @size.times do |a|
          run_color = false
          run = 0
          history = [0, 0, 0, 0, 0, 0, 0]
          @size.times do |b|
            c = dir == 0 ? @modules[a * @size + b] : @modules[b * @size + a]
            if c == run_color
              run += 1
              if run == 5
                result += 3
              elsif run > 5
                result += 1
              end
            else
              finder_add_history(run, history)
              result += finder_count(history) * 40 unless run_color
              run_color = c
              run = 1
            end
          end
          result += finder_terminate(run_color, run, history) * 40
        end
      end
      (@size - 1).times do |y|
        (@size - 1).times do |x|
          c = @modules[y * @size + x]
          if c == @modules[y * @size + x + 1] && c == @modules[(y + 1) * @size + x] && c == @modules[(y + 1) * @size + x + 1]
            result += 3
          end
        end
      end
      dark = 0
      @modules.each { |m| dark += 1 if m }
      total = @size * @size
      k = ((dark * 20 - total * 10).abs + total - 1) / total - 1
      result + k * 10
    end

    #: (Array[Integer]) -> Integer
    def finder_count(h)
      n = h[1]
      core = n > 0 && h[2] == n && h[3] == n * 3 && h[4] == n && h[5] == n
      a = core && h[0] >= n * 4 && h[6] >= n ? 1 : 0
      b = core && h[6] >= n * 4 && h[0] >= n ? 1 : 0
      a + b
    end

    #: (bool, Integer, Array[Integer]) -> Integer
    def finder_terminate(run_color, run, history)
      if run_color
        finder_add_history(run, history)
        run = 0
      end
      run += @size
      finder_add_history(run, history)
      finder_count(history)
    end

    #: (Integer, Array[Integer]) -> void
    def finder_add_history(run, history)
      run += @size if history[0] == 0
      history.pop
      history.unshift(run)
    end
  end

  class Controller
    # <%== qr_code_svg(url, size: 160) %>: an inline SVG QR code.
    def qr_code_svg(text, size: 200)
      Facet.raw(QRCode.svg(text.to_s, size: size))
    end
  end
end
