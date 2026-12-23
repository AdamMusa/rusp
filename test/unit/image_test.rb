# Facet::Image (lib/facet/storage/image.rb), the in-binary codec behind
# attachment variants: decoders for PNG (palette + tRNS, 1-bit grey,
# Adam7), JPEG (progressive, restart markers, EXIF orientation), GIF and
# lossless WebP; resizing; and every encoder, read back by the decoders.
# The small fixtures (also in test/fixtures/images) were made once with
# ImageMagick and cwebp, whose pixel values the expectations repeat.
class ImageTest < Facet::TestCase
  JPEG_ORIENT6_PROGRESSIVE = # 120x80 stored, EXIF orientation 6, 4:2:0, progressive
    "ffd8ffe1002e45786966000049492a000800000002000f0102000400000043616d0012010300010000000600000000000000" \
    "ffe000104a46494600010100000100010000ffdb0043000302020302020303030304030304050805050404050a070706080c" \
    "0a0c0c0b0a0b0b0d0e12100d0e110e0b0b1016101113141515150c0f171816141812141514ffdb0043010304040504050905" \
    "0509140d0b0d1414141414141414141414141414141414141414141414141414141414141414141414141414141414141414" \
    "141414141414ffc20011080050007803012200021101031101ffc40019000101010101010000000000000000000000080607" \
    "0904ffc4001b01010002030101000000000000000000000006080305070409ffda000c03010002100310000001e7220b6a40" \
    "01b2c6ecbc5cc76222d4540000e3826df4e0001b2c6ecbc5cc76222d4540000e38c0ad45d5df30237cc08df6cb87d2da38e7" \
    "d6a31caf8a4e6a304e6a304e6a3079a42f0cb00014b4d34b4573d2e3806d40000f3485a9d18002969a6968ae7a5c700da800" \
    "01ffc40017100101010100000000000000000000000030060720ffda0008010100010502ee75e75e75e75e75f187c61f187c" \
    "61f180ffc4002e11000000080d0501000000000000000000000102111663a2e20304050607121317203031336410223682b3" \
    "51ffda0008010301013f01eb497e291bf4fa1191497e291bf4fa1186f0f8adba1787c56dd0bc3e2b6e84e29cc924970b2558" \
    "d9da1bbab1cd54a115a185f86d410e5ecbc0872f65e04397b2f021cbd97b0406e0b220370587ffc4003011000000070e0701" \
    "0000000000000000000001031663a2e102040611141720303335416482e20507104252b2f061ffda0008010201013f01eafd" \
    "b075f6350fdb075f63466cb38a6f09b2ce29bc26cb38a6f0e37cbb91bc0a179547145d9fa217901b2995681b2995681b2995" \
    "681b29956d08537416d3ec2a88537416d3ec2a3fffc4001b10000105010100000000000000000000003004058283c1c220ff" \
    "da0008010100063f02f6a23a7511d3a88e9d4474ea23a778a7b3bc53d9de29ecef14f6778a7b07ffc4001410010000000000" \
    "0000000000000000000070ffda0008010100013f21160000011111ffda000c03010002000300000010ff00ff00e9f7df7dff" \
    "00ff00e9f7df7dc71c64f7df7d082094f3cf3c082094f3cf3cffc4001c1100020202030000000000000000000000011120b1" \
    "21304051f0ffda0008010301013f10e1fdf6eefbb122e5f5137948cd999ac51d1628c7ffc4001c1100020202030000000000" \
    "00000000000011b130311021405171ffda0008010201013f10ca4902490555787fe84dc3ecd7166665b6ff00ffc400141001" \
    "00000000000000000000000000000070ffda0008010100013f101611111cccccffd9"
  JPEG_RESTART = # 120x80 baseline 4:2:0, restart interval 2
    "ffd8ffe000104a46494600010100000100010000ffdb0043000302020302020303030304030304050805050404050a070706" \
    "080c0a0c0c0b0a0b0b0d0e12100d0e110e0b0b1016101113141515150c0f171816141812141514ffdb004301030404050405" \
    "09050509140d0b0d141414141414141414141414141414141414141414141414141414141414141414141414141414141414" \
    "1414141414141414ffc00011080050007803012200021101031101ffc4001800010101010100000000000000000000000009" \
    "070806ffc4001c100100000701000000000000000000000000080946478485c3c4ffc4001a01010003010101000000000000" \
    "0000000000070809060405ffc400361100010004080a0b010000000000000000000211a3e301030412171864650506070813" \
    "14348183e215212331323637b1b2b3b451ffdd00040002ffda000c03010002110311003f00e7401061aa60001fffd0e74010" \
    "61aa61b1c3bd418fd58e363877a831fabe261ad823377ca02b1e72fe94617e07e9893fffd1f76028f99c40001fffd2f76028" \
    "f99c40001fffd3e7401061aa60001fffd4e7401061aa61b1c3bd418fd58e363877a831fabe261ad823377ca02b1e72fe9461" \
    "7e07e9893fffd5f76028f99c40001fffd6f76028f99c40001fffd7e7418109c2ac97c307c58dac3dd4d9d1be8c082ac97c30" \
    "7c2b0f7536747fffd0e7418109c2ac97c307c58dac3dd4d9d1beb63877a831fab87d4b64c57874fee70f8ed9bbf4360094cb" \
    "fa567cc99d5a152d69a28f7e961feafb88e328b94da49c5795e2a6a7abeb133b4d24f9ba38c4233c13105ae64df140a5afad" \
    "4a87ffd1f7628c083e8cad8cf9cae143b6f64f09ce28c05195b19f38a1db7b2787ffd2f7628c083e8cad8cf9cae143b6f64f" \
    "09ce28c05195b19f38a1db7b2787ffd39ee0354ce1c0003fffd49ee0354ce1c296c98af0e9fdc9a4a5b262bc3a7f722aca97" \
    "9425bc3fb503dd21da11dfed09ffd5aa60000003ffd6aa60000003ffd79ee0354ce1c0003fffd09ee0354ce1c296c98af0e9" \
    "fdc9a4a5b262bc3a7f722aca979425bc3fb503dd21da11dfed09ffd1aa60000003ffd2aa60000003ffd9"
  GIF_TRANS = # 60x40: left half red, right half transparent
    "4749463839613c002800f00000000000ff000021f90401000000002c000000003c0028000002708c8fa96be00fa39c8ed97b" \
    "a8de0ffbc585d34766e25995248aaa2b2bba1f1ccb181dda37bee917dff331801ae19038322a90492582297126a011e993da" \
    "b136b0292db76bfd02b45b2e39203ea7c96bef57fd66c7dd66799d8e85dfc373fe5edae69767378847a557287848b8680855" \
    "00003b"
  WEBP_LOSSLESS = # 120x80 quadrants: red, lime / blue, white
    "524946463a000000574542505650384c2e0000002f77c013001f201048de1f3a8df9171014fc1fddfc47640f804880c4939e" \
    "f4a491038488fe4fc068a991849e1a09"
  WEBP_LOSSY = # the same, lossy (VP8): not supported
    "52494646be0000005745425056503820b2000000d008009d012a780050003eed6caf5129a62422aa6801301d896300d3224c" \
    "7e4bf8aba71bf1819bffba01fd54085e35d064a999998a55610b2cce6ad9028d0002ad91c0a2176110f16aae732c69d58800" \
    "fee968c2e5d1bed4635ba396bfc50f6c00658076babcdd165b4755ffc083cbb25ffc083d3b23e83caaf01a10b486f8e52582" \
    "e1676f2cfbfbf3770957f16519b7f702c11d9a8c430a77fc7876d955f0f4d24248670ec5f6285eefdde549f000000000"
  PNG_PALETTE_ADAM7 = # 9x7 palette + tRNS, interlaced
    "89504e470d0a1a0a0000000d49484452000000090000000708030000019a42a7c4000000bd504c5445ff0000d5002baa0055" \
    "8000805500aa2b00d50000ffff0000ff0000ff0000ff0000ff0000ff0000ff0000ff0000d5002bd5002bd5002bd5002bd500" \
    "2bd5002bd5002bd5002baa0055aa0055aa0055aa0055aa0055aa0055aa0055aa005580008080008080008080008080008080" \
    "00808000808000805500aa5500aa5500aa5500aa5500aa5500aa5500aa5500aa2b00d52b00d52b00d52b00d52b00d52b00d5" \
    "2b00d52b00d50000ff0000ff0000ff0000ff0000ff0000ff0000ff0000ff235748920000003f74524e53000000000000001c" \
    "3955718eaac6e31c3955718eaac6e31c3955718eaac6e31c3955718eaac6e31c3955718eaac6e31c3955718eaac6e31c3955" \
    "718eaac6e344bd6e78000000544944415408d705c1870242000005c067cb4a56d951595945d9feffb3dc010a04d0450d5e42" \
    "5682bc395e00769cd71ddc499471b55d1f69feae304ccb06e2ac5e34dd302d50e13d8a1fcf5702a6693fdfaefffd0ff88a07" \
    "a2f3e51edb0000000049454e44ae426082"
  PNG_GREY1 = # 6x2 1-bit grey: top row white, bottom row black
    "89504e470d0a1a0a0000000d4948445200000006000000020100000000532690f30000000c4944415408d763f8c3c0000002" \
    "f800fd97cc08250000000049454e44ae426082"
  PNG_PALETTE2_TRNS = # 4x2 2-bit palette: red, lime at (1,0), transparent at (3,1)
    "89504e470d0a1a0a0000000d494844520000000400000002020300000002c695f000000009504c5445000000ff000000ff00" \
    "f483bf7e0000000174524e530040e6d8660000000c4944415408d7634865080100018700ba2284704a0000000049454e44ae" \
    "426082"

  def hx(s)
    [s].pack("H*").b
  end

  def byte(n)
    hx((n & 255).to_s(16).rjust(2, "0"))
  end

  def be32(n)
    hx((n & 0xffffffff).to_s(16).rjust(8, "0"))
  end

  def crc32(s)
    c = 0xffffffff
    s.each_byte do |b|
      c ^= b
      8.times { c = (c & 1) == 1 ? (0xedb88320 ^ (c >> 1)) : (c >> 1) }
    end
    c ^ 0xffffffff
  end

  def chunk(type, data)
    be32(data.bytesize) + type.b + data + be32(crc32(type.b + data))
  end

  # A w x h RGB PNG (one stored deflate block): left half red, right half blue.
  def png_halves(w, h)
    raw = "".b
    h.times do
      raw << byte(0)
      w.times { |x| raw << (x < w / 2 ? hx("ff0000") : hx("0000ff")) }
    end
    a = 1
    b = 0
    raw.each_byte do |x|
      a = (a + x) % 65521
      b = (b + a) % 65521
    end
    n = raw.bytesize
    z = hx("7801") + byte(1) + byte(n) + byte(n >> 8) + byte(n ^ 0xffff) + byte((n ^ 0xffff) >> 8) + raw + be32((b << 16) | a)
    ihdr = be32(w) + be32(h) + hx("0802000000")
    hx("89504e470d0a1a0a") + chunk("IHDR", ihdr) + chunk("IDAT", z) + chunk("IEND", "".b)
  end

  def rgba(bytes, x, y)
    Facet::Image.pixel(bytes, x, y)
  end

  def near(want, got, tol)
    4.times do |i|
      sh = 24 - 8 * i
      return false if (((want >> sh) & 255) - ((got >> sh) & 255)).abs > tol
    end
    true
  end

  def test_png_decode_and_resize_every_format
    src = png_halves(8, 4)
    assert_equal [8, 4], Facet::Image.size(src)
    assert_equal 0xff0000ff, rgba(src, 0, 0)
    assert_equal 0x0000ffff, rgba(src, 7, 3)
    png = Facet::Image.resize(src, 4, 4, "png").to_s
    assert_equal [4, 2], Facet::Image.size(png)
    assert_equal 0xff0000ff, rgba(png, 0, 0)
    assert_equal 0x0000ffff, rgba(png, 3, 1)
    webp = Facet::Image.resize(src, 4, 4, "webp").to_s
    assert_equal "RIFF", webp[0, 4]
    assert_equal [4, 2], Facet::Image.size(webp)
    assert_equal 0xff0000ff, rgba(webp, 0, 1)
    assert_equal 0x0000ffff, rgba(webp, 3, 0)
    gif = Facet::Image.resize(src, 4, 4, "gif").to_s
    assert_equal "GIF89a", gif[0, 6]
    assert_equal 0xff0000ff, rgba(gif, 1, 1)
    assert_equal 0x0000ffff, rgba(gif, 2, 0)
    jpg = Facet::Image.resize(src, 16, 16, "jpeg").to_s
    assert_equal [8, 4], Facet::Image.size(jpg)
    assert near(0xff0000ff, rgba(jpg, 0, 0), 40)
    assert near(0x0000ffff, rgba(jpg, 7, 3), 40)
  end

  def test_resize_fits_the_box_and_never_enlarges
    src = png_halves(8, 4)
    assert_equal [8, 4], Facet::Image.size(Facet::Image.resize(src, 100, 100, "png").to_s)
    assert_equal [8, 4], Facet::Image.size(Facet::Image.resize(src, 99_999, 99_999, "png").to_s)
    assert_equal [2, 1], Facet::Image.size(Facet::Image.resize(src, 2, 100, "png").to_s)
    assert_equal [1, 1], Facet::Image.size(Facet::Image.resize(src, 1, 1, "png").to_s)
    assert_equal [6, 3], Facet::Image.size(Facet::Image.resize(src, 100, 3, "png").to_s)
    # a two-colour box averages to the colour between them
    mid = Facet::Image.resize(src, 1, 1, "png").to_s
    assert near(0x800080ff, rgba(mid, 0, 0), 1)
  end

  def test_png_palette_trns_grey_and_interlace
    il = hx(PNG_PALETTE_ADAM7)
    assert_equal [9, 7], Facet::Image.size(il)
    assert_equal 0xff000000, rgba(il, 0, 0)
    assert_equal 0xd5002b1c, rgba(il, 1, 1)
    assert_equal 0x0000ffe3, rgba(il, 8, 6)
    g = hx(PNG_GREY1)
    assert_equal 0xffffffff, rgba(g, 2, 0)
    assert_equal 0x000000ff, rgba(g, 5, 1)
    pt = hx(PNG_PALETTE2_TRNS)
    assert_equal 0x00ff00ff, rgba(pt, 1, 0)
    assert_equal 0xff0000ff, rgba(pt, 3, 0)
    assert_equal 0, rgba(pt, 3, 1) & 255
    # transparency survives a re-encode as PNG and WebP; GIF keeps 1-bit alpha
    assert_equal 0, rgba(Facet::Image.resize(pt, 4, 2, "png").to_s, 3, 1) & 255
    assert_equal 0, rgba(Facet::Image.resize(pt, 4, 2, "webp").to_s, 3, 1) & 255
    assert_equal 0, rgba(Facet::Image.resize(pt, 4, 2, "gif").to_s, 3, 1) & 255
    assert_equal 0x00ff00ff, rgba(Facet::Image.resize(pt, 4, 2, "gif").to_s, 1, 0)
  end

  def test_jpeg_progressive_with_exif_orientation
    j = hx(JPEG_ORIENT6_PROGRESSIVE)
    assert_equal [80, 120], Facet::Image.size(j) # shown rotated a quarter turn clockwise
    assert near(0x0000ffff, rgba(j, 5, 5), 40)     # blue (was bottom left)
    assert near(0xff0000ff, rgba(j, 74, 5), 40)    # red (was top left)
    assert near(0xffffffff, rgba(j, 5, 114), 40)   # white
    assert near(0x00ff00ff, rgba(j, 74, 114), 40)  # lime
    t = Facet::Image.resize(j, 40, 40, "png").to_s
    assert_equal [27, 40], Facet::Image.size(t)
    assert near(0x0000ffff, rgba(t, 1, 1), 40)
    assert near(0x00ff00ff, rgba(t, 25, 38), 40)
  end

  def test_jpeg_restart_markers_and_shrink_on_load
    j = hx(JPEG_RESTART)
    assert_equal [120, 80], Facet::Image.size(j)
    assert near(0xff0000ff, rgba(j, 5, 5), 40)
    assert near(0x00ff00ff, rgba(j, 114, 5), 40)
    assert near(0x0000ffff, rgba(j, 5, 74), 40)
    # a 15x10 target decodes the JPEG at 1/8 (DC terms only): same colours
    t = Facet::Image.resize(j, 15, 15, "png").to_s
    assert_equal [15, 10], Facet::Image.size(t)
    assert near(0xff0000ff, rgba(t, 1, 1), 40)
    assert near(0xffffffff, rgba(t, 13, 8), 40)
  end

  def test_gif_and_lossless_webp
    g = hx(GIF_TRANS)
    assert_equal [60, 40], Facet::Image.size(g)
    assert_equal 0xff0000ff, rgba(g, 2, 10)
    assert_equal 0, rgba(g, 50, 10) & 255
    w = hx(WEBP_LOSSLESS)
    assert_equal [120, 80], Facet::Image.size(w)
    assert_equal 0xff0000ff, rgba(w, 5, 5)
    assert_equal 0x00ff00ff, rgba(w, 114, 5)
    assert_equal 0x0000ffff, rgba(w, 5, 74)
    assert_equal 0xffffffff, rgba(w, 114, 74)
  end

  def test_unreadable_input_answers_nil
    assert_nil Facet::Image.resize("", 10, 10, "png")
    assert_nil Facet::Image.resize("not an image at all", 10, 10, "png")
    assert_nil Facet::Image.resize(hx(WEBP_LOSSY), 10, 10, "png") # lossy WebP: not supported
    assert_nil Facet::Image.resize(png_halves(8, 4), 10, 10, "bmp") # not a format Facet writes
    assert_nil Facet::Image.size(png_halves(8, 4)[0, 40])            # truncated
    assert_nil Facet::Image.size(hx(GIF_TRANS)[0, 30])
    # a header claiming 100000 x 100000 pixels is refused before any allocation
    huge = hx("89504e470d0a1a0a") + chunk("IHDR", be32(100_000) + be32(100_000) + hx("0802000000")) + chunk("IEND", "".b)
    assert_nil Facet::Image.size(huge)
    # truncated or corrupted JPEG and WebP data never crash: some pixels or nil
    j = hx(JPEG_ORIENT6_PROGRESSIVE)
    [100, 300, 600, j.bytesize - 3].each { |n| Facet::Image.resize(j[0, n].to_s, 20, 20, "png") }
    w = hx(WEBP_LOSSLESS)
    (12...w.bytesize).each { |n| Facet::Image.resize(w[0, n].to_s, 20, 20, "png") }
    assert_equal(-1, rgba(png_halves(8, 4), 8, 0)) # outside the image
  end

  def test_format_codes
    assert_equal 1, Facet::Image.format_code("png")
    assert_equal 2, Facet::Image.format_code("jpg")
    assert_equal 2, Facet::Image.format_code("jpeg")
    assert_equal 3, Facet::Image.format_code("gif")
    assert_equal 4, Facet::Image.format_code("webp")
    assert_equal 0, Facet::Image.format_code("tiff")
  end
end
