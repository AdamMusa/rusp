# Facet::Escape -- HTML and JSON escaping written straight into an output
# buffer.
#
# A template appends every `<%= value %>` to its buffer. Escaping first
# into a new String and then appending that (two copies, one allocation,
# a regexp test) is most of the cost of rendering a page of user content,
# so the escapers here append to the buffer in place: one scan of the
# source (16 bytes at a time while nothing needs escaping), one growth of
# the buffer to the exact size, one copy.
#
# The buffer is a Spinel String passed to C as its bytes; C finds the
# String that owns those bytes (the payload header names it) and grows it
# through the runtime's own growth path. When the bytes are not a live,
# mutable buffer (a frozen or shared String), the C side declines and the
# Ruby fallback appends an escaped copy instead -- same result, slower.
module Facet
  module Escape
    ffi_source <<~C
      #include <stdint.h>
      #include <string.h>

      /* Extra bytes each byte needs: & -> &amp; (+4), < > -> &lt; &gt; (+3),
         " -> &quot; (+5), ' -> &#39; (+4). */
      static const unsigned char facet_html_extra[256] = {
        ['&'] = 4, ['<'] = 3, ['>'] = 3, ['"'] = 5, ['\\''] = 4,
      };

      /* The String whose live, mutable bytes `dst` is, or NULL. */
      static sp_String *facet_out_buffer(const char *dst) {
        sp_String *h = sp_str_fd_owner(dst);
        if (!h || h->data != dst || sp_String_is_immutable(h)) return NULL;
        return h;
      }

      /* Bytes before the first one that needs an HTML escape. */
      static size_t facet_html_clean_prefix(const unsigned char *p, size_t n) {
        size_t i = 0;
        while (n - i >= 8) {
          unsigned char hit = facet_html_extra[p[i]] | facet_html_extra[p[i + 1]] | facet_html_extra[p[i + 2]] |
                              facet_html_extra[p[i + 3]] | facet_html_extra[p[i + 4]] | facet_html_extra[p[i + 5]] |
                              facet_html_extra[p[i + 6]] | facet_html_extra[p[i + 7]];
          if (hit) break;
          i += 8;
        }
        while (i < n && !facet_html_extra[p[i]]) i++;
        return i;
      }

      static char *facet_html_write(char *w, const unsigned char *p, size_t n) {
        for (size_t i = 0; i < n; i++) {
          unsigned char c = p[i];
          if (!facet_html_extra[c]) { *w++ = (char)c; continue; }
          switch (c) {
            case '&': memcpy(w, "&amp;", 5); w += 5; break;
            case '<': memcpy(w, "&lt;", 4); w += 4; break;
            case '>': memcpy(w, "&gt;", 4); w += 4; break;
            case '"': memcpy(w, "&quot;", 6); w += 6; break;
            default: memcpy(w, "&#39;", 5); w += 5; break;
          }
        }
        return w;
      }

      static void facet_out_commit(sp_String *h, int64_t len) {
        h->len = len;
        h->data[len] = 0;
        sp_fd_publish(h);
      }

      /* Appends src (n bytes) to dst, HTML-escaped: the five characters
         & < > " ' and nothing else (ERB::Util.h). Answers the new length,
         or -1 when dst is not a live buffer (the caller falls back). */
      long facet_html_append(const char *dst, const char *src, long n) {
        sp_String *h = facet_out_buffer(dst);
        if (!h) return -1;
        const unsigned char *p = (const unsigned char *)src;
        size_t clean = facet_html_clean_prefix(p, (size_t)n);
        size_t extra = 0;
        for (size_t i = clean; i < (size_t)n; i++) extra += facet_html_extra[p[i]];
        int64_t at = h->len;
        if (!sp_fd_grow(h, at + n + (int64_t)extra)) return -1;
        char *w = h->data + at;
        memcpy(w, src, clean);
        w += clean;
        if (extra) w = facet_html_write(w, p + clean, (size_t)n - clean);
        else { memcpy(w, src + clean, (size_t)n - clean); w += (size_t)n - clean; }
        facet_out_commit(h, (int64_t)(w - h->data));
        return (long)h->len;
      }

      /* Index of the first byte that needs an HTML escape, or -1. */
      long facet_html_scan(const char *src, long n) {
        size_t i = facet_html_clean_prefix((const unsigned char *)src, (size_t)n);
        return i == (size_t)n ? -1 : (long)i;
      }

      /* Appends a JSON string literal: quotes, \\" \\\\ and control
         characters escaped (\\n \\r \\t \\b \\f, else \\u00XX); everything else,
         UTF-8 included, raw. -1 when dst is not a live buffer. */
      long facet_json_str_append(const char *dst, const char *src, long n) {
        sp_String *h = facet_out_buffer(dst);
        if (!h) return -1;
        const unsigned char *p = (const unsigned char *)src;
        size_t extra = 2;
        for (long i = 0; i < n; i++) {
          unsigned char c = p[i];
          if (c < 0x20) extra += (c == '\\n' || c == '\\r' || c == '\\t' || c == '\\b' || c == '\\f') ? 1 : 5;
          else if (c == '"' || c == '\\\\') extra += 1;
        }
        int64_t at = h->len;
        if (!sp_fd_grow(h, at + n + (int64_t)extra)) return -1;
        char *w = h->data + at;
        *w++ = '"';
        if (extra == 2) { memcpy(w, src, (size_t)n); w += n; }
        else {
          static const char hex[] = "0123456789abcdef";
          for (long i = 0; i < n; i++) {
            unsigned char c = p[i];
            if (c >= 0x20 && c != '"' && c != '\\\\') { *w++ = (char)c; continue; }
            *w++ = '\\\\';
            switch (c) {
              case '"': *w++ = '"'; break;
              case '\\\\': *w++ = '\\\\'; break;
              case '\\n': *w++ = 'n'; break;
              case '\\r': *w++ = 'r'; break;
              case '\\t': *w++ = 't'; break;
              case '\\b': *w++ = 'b'; break;
              case '\\f': *w++ = 'f'; break;
              default: *w++ = 'u'; *w++ = '0'; *w++ = '0'; *w++ = hex[c >> 4]; *w++ = hex[c & 15]; break;
            }
          }
        }
        *w++ = '"';
        facet_out_commit(h, (int64_t)(w - h->data));
        return (long)h->len;
      }

      /* Appends an integer in decimal; -1 when dst is not a live buffer. */
      long facet_int_append(const char *dst, long v) {
        sp_String *h = facet_out_buffer(dst);
        if (!h) return -1;
        char tmp[24]; int k = 0;
        unsigned long u = v < 0 ? 0UL - (unsigned long)v : (unsigned long)v;
        do { tmp[k++] = (char)('0' + u % 10); u /= 10; } while (u);
        if (v < 0) tmp[k++] = '-';
        int64_t at = h->len;
        if (!sp_fd_grow(h, at + k)) return -1;
        char *w = h->data + at;
        while (k) *w++ = tmp[--k];
        facet_out_commit(h, (int64_t)(w - h->data));
        return (long)h->len;
      }
    C

    # The Strings go in pointer slots: Spinel hands C the bytes of a
    # String there as they are (a :str argument may be a copy, which for
    # the output buffer would mean copying the whole page on every value).
    ffi_func :facet_html_append, [:ptr, :ptr, :long], :long
    ffi_func :facet_html_scan, [:ptr, :long], :long
    ffi_func :facet_json_str_append, [:ptr, :ptr, :long], :long
    ffi_func :facet_int_append, [:ptr, :long], :long

    # out << h(s), in place.
    #: (String, String) -> String
    def self.html_into(out, s)
      if Escape.facet_html_append(out, s, s.bytesize) < 0
        out << Escape.html_copy(s)
      end
      out
    end

    # An escaped copy of s (s itself when nothing needs escaping).
    #: (String) -> String
    def self.html(s)
      i = Escape.facet_html_scan(s, s.bytesize)
      return s if i < 0
      out = +""
      out << s.byteslice(0, i).to_s
      rest = s.byteslice(i, s.bytesize - i).to_s
      if Escape.facet_html_append(out, rest, rest.bytesize) < 0
        out << Escape.html_copy(rest)
      end
      out
    end

    # The portable escape (no in-place append).
    #: (String) -> String
    def self.html_copy(s)
      s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub("\"", "&quot;").gsub("'", "&#39;")
    end

    # out << s as a JSON string literal, in place.
    #: (String, String) -> String
    def self.json_str_into(out, s)
      if Escape.facet_json_str_append(out, s, s.bytesize) < 0
        out << JSON.generate(s)
      end
      out
    end

    # out << n.to_s, in place.
    #: (String, Integer) -> String
    def self.int_into(out, n)
      out << n.to_s if Escape.facet_int_append(out, n) < 0
      out
    end
  end

  # `<%= value %>` as compiled templates write it: appended to the buffer,
  # HTML-escaped unless it is a SafeString (helpers' output).
  #: (String, untyped) -> String
  def self.out_into(out, v)
    if v.is_a?(String)
      Escape.html_into(out, v)
    elsif v.is_a?(Integer)
      Escape.int_into(out, v)
    elsif v.is_a?(SafeString)
      out << v.to_s
    elsif v.nil?
      out
    else
      Escape.html_into(out, v.to_s)
    end
  end

  # A value as JSON, appended to `out` without building an intermediate
  # String for Strings, Integers, nil and booleans.
  #: (String, untyped) -> String
  def self.json_value_into(out, v)
    if v.is_a?(String)
      Escape.json_str_into(out, v)
    elsif v.is_a?(Integer)
      Escape.int_into(out, v)
    elsif v.nil?
      out << "null"
    elsif v == true
      out << "true"
    elsif v == false
      out << "false"
    else
      out << JSON.generate(v)
    end
  end
end
