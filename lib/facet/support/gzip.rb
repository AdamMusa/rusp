# Facet::Gzip -- gzip (RFC 1952) through the system zlib (libz ships with
# macOS and every Linux), for responses compressed once and served many
# times (Facet::PageCache keeps both forms of a cached page).
#
#   Facet::Gzip.compress(html)          # level 6
#   Facet::Gzip.compress(html, 1)       # fastest
#   Facet::Gzip.accepts?(request)       # Accept-Encoding allows gzip?
module Facet
  module Gzip
    ffi_lib "z"
    ffi_source <<~C
      #include <stdlib.h>
      #include <string.h>
      #include <zlib.h>

      /* Output buffer per thread, grown as needed and kept (pages are
         compressed again whenever they change). */
      static _Thread_local unsigned char *facet_gz_buf = NULL;
      static _Thread_local size_t facet_gz_cap = 0;

      /* gzip(data[0..n)) at `level` as a binary String; empty on failure. */
      const char *facet_gzip(const char *data, long n, long level) {
        sp_ffi_bin_len = 0;
        if (n < 0) return "";
        z_stream z;
        memset(&z, 0, sizeof z);
        if (deflateInit2(&z, (int)level, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY) != Z_OK) return "";
        size_t bound = deflateBound(&z, (uLong)n) + 32;
        if (bound > facet_gz_cap) {
          unsigned char *b = (unsigned char *)realloc(facet_gz_buf, bound);
          if (!b) { deflateEnd(&z); return ""; }
          facet_gz_buf = b;
          facet_gz_cap = bound;
        }
        z.next_in = (Bytef *)data;
        z.avail_in = (uInt)n;
        z.next_out = facet_gz_buf;
        z.avail_out = (uInt)facet_gz_cap;
        int rc = deflate(&z, Z_FINISH);
        size_t out = z.total_out;
        deflateEnd(&z);
        if (rc != Z_STREAM_END) return "";
        sp_ffi_bin_len = (int)out;
        return (const char *)facet_gz_buf;
      }

      long facet_crc32(const char *data, long n) { return (long)crc32(0L, (const Bytef *)data, (uInt)n); }
    C
    ffi_func :facet_gzip, [:str, :long, :long], :binstr
    ffi_func :facet_crc32, [:str, :long], :long

    # Zlib.crc32
    #: (String) -> Integer
    def self.crc32(data)
      Gzip.facet_crc32(data, data.bytesize)
    end

    #: (String, ?Integer) -> String
    def self.compress(data, level = 6)
      Gzip.facet_gzip(data, data.bytesize, level)
    end

    # Does the request's Accept-Encoding allow gzip (and not refuse it with q=0)?
    #: (Facet::Request) -> bool
    def self.accepts?(request)
      ae = request["accept-encoding"]
      return false if ae.nil?
      i = ae.index("gzip")
      return false if i.nil?
      rest = ae[i + 4, 8].to_s
      !(rest.start_with?(";q=0") && !rest.start_with?(";q=0."))
    end
  end
end
