# Rusp::MySQL -- a MySQL client in Ruby: the client/server protocol over
# Rusp's own sockets (lib/rusp/net/socket.rb), no libmysqlclient or
# mariadb-connector-c.
#
# * handshake v10, HandshakeResponse41, auth switch; caching_sha2_password
#   (fast path; full authentication sends the password over a Unix socket,
#   or RSA-OAEP-encrypted with the server's public key over TCP -- the RSA
#   step is Rusp::MySQL::RSA, modular exponentiation in Ruby) and
#   mysql_native_password (SHA-1/SHA-256 from Digest: no OpenSSL);
# * statements with binds: COM_STMT_PREPARE once per SQL text and
#   connection, then COM_STMT_EXECUTE with the binary protocol (typed
#   parameters, binary rows decoded by column type); statements without
#   binds: COM_QUERY and the text protocol;
# * column definitions -> SQLite type codes per cell (as gems/rusp_pg/postgresql.rb);
# * ERR packets -> Rusp's error classes (ActiveRecord::RecordNotUnique, ...) by error number.
#
# The session runs with sql_mode ANSI_QUOTES (double-quoted identifiers,
# as SQLite and PostgreSQL), PIPES_AS_CONCAT, NO_BACKSLASH_ESCAPES and
# strict mode, time_zone +00:00 and utf8mb4, so the ORM's SQL is the same
# on all three databases. TLS: rusp/db_tls (ssl_mode). Not done: compression, LOCAL INFILE.
# (its core libraries come first: the `needs` lines of integration.rusp)

module Rusp
  # The hot part of reading a prepared statement's result: the column
  # definitions MySQL sends with every execution, and the binary rows,
  # parsed in C straight out of the socket's input buffer into the
  # statement's result store (rusp_rr_* in lib/rusp/record/adapters/sqlite.rb):
  # no String per packet, per cell or per column name. The packet that
  # ends the rows (EOF/OK, ERR), a packet of 16 MB or more and a FLOAT
  # column stop the parser and are read in Ruby.
  module MyNative
    ffi_source <<~'C'
      #include <stdint.h>
      #include <string.h>
      #include <stdio.h>
      extern char *rusp_rr_bytes(intptr_t h, intptr_t len, int t);
      extern intptr_t rusp_rr_add_int(intptr_t h, intptr_t v);
      extern intptr_t rusp_rr_add_dbl(intptr_t h, double d);
      extern intptr_t rusp_rr_add_null(intptr_t h);
      extern intptr_t rusp_rr_row_done(intptr_t h);
      extern intptr_t rusp_rr_set_kind(intptr_t h, intptr_t i, intptr_t k, intptr_t aux);
      extern const int64_t *rusp_rr_kinds(intptr_t h, intptr_t *n);
      extern const int64_t *rusp_rr_auxs(intptr_t h);
      extern intptr_t rusp_rr_names_begin(intptr_t h);
      extern intptr_t rusp_rr_names_push(intptr_t h, const char *s, intptr_t len);
      extern intptr_t rusp_rr_names_end(intptr_t h);
      /* Why a parser stopped: 1 needs more input (rusp_my_need bytes from
         the read position), 3 malformed, 4 a packet for Ruby (not
         consumed), 5 a value only Ruby decodes (not consumed), 6 out of
         memory. rusp_my_seq: the sequence id of the last packet read. */
      static intptr_t rusp_my_stop_v, rusp_my_need_v, rusp_my_seq_v, rusp_my_same_v;
      /* The packet that ended the rows (stop 2): 0 nothing in it, 1 an EOF
         (status), 2 an OK (status, affected rows, insert id). */
      static intptr_t rusp_my_eofkind_v, rusp_my_status_v, rusp_my_changes_v, rusp_my_lastid_v;
      static intptr_t rusp_my_u16(const unsigned char *p) { return (intptr_t)p[0] | ((intptr_t)p[1] << 8); }
      static intptr_t rusp_my_u24(const unsigned char *p) { return (intptr_t)p[0] | ((intptr_t)p[1] << 8) | ((intptr_t)p[2] << 16); }
      static uint32_t rusp_my_u32(const unsigned char *p) {
        return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
      }
      static int64_t rusp_my_i64(const unsigned char *p) {
        uint64_t v = 0;
        for (int k = 7; k >= 0; k--) v = (v << 8) | p[k];
        return (int64_t)v;
      }
      /* A length-encoded integer at m[*p] (m has n bytes): 1, or 0 when it
         runs past the end or is the NULL marker. An 8-byte value above
         2^62 is refused too (the callers' `p + l > len` would overflow and
         pass: a hostile server's 0x7fff... length made memchr and the name
         copy read far past the packet; such a value is never a length, and
         an OK's counts that large are read in Ruby). */
      static int rusp_my_lenenc(const unsigned char *m, intptr_t n, intptr_t *p, intptr_t *out) {
        if (*p >= n) return 0;
        unsigned c = m[*p];
        if (c < 251) { *out = c; *p += 1; return 1; }
        if (c == 0xfc) { if (*p + 3 > n) return 0; *out = rusp_my_u16(m + *p + 1); *p += 3; return 1; }
        if (c == 0xfd) { if (*p + 4 > n) return 0; *out = rusp_my_u24(m + *p + 1); *p += 4; return 1; }
        if (c == 0xfe) {
          if (*p + 9 > n) return 0;
          int64_t v = rusp_my_i64(m + *p + 1);
          if (v < 0 || v > ((int64_t)1 << 62)) return 0;
          *out = (intptr_t)v; *p += 9; return 1;
        }
        return 0;
      }
      static int rusp_my_text(intptr_t h, const char *s, intptr_t l, int t) {
        char *w = rusp_rr_bytes(h, l, t);
        if (!w) return 0;
        if (l > 0) memcpy(w, s, (size_t)l);
        return 1;
      }
      /* The column definitions of a result (n packets, and the EOF after
         them unless eof is 0) into store h: types and charsets as the
         per-column kinds, names compared with the last execution's
         (rusp_my_same). Nothing is consumed unless all of them are there. */
      intptr_t rusp_my_cols(intptr_t h, const char *buf, intptr_t pos, intptr_t end, intptr_t n, intptr_t eof) {
        const unsigned char *b = (const unsigned char *)buf;
        intptr_t q = pos, seq = rusp_my_seq_v;
        intptr_t total = n + (eof ? 1 : 0);
        for (intptr_t i = 0; i < total; i++) {
          if (end - q < 4) { rusp_my_need_v = q - pos + 4; rusp_my_stop_v = 1; return pos; }
          intptr_t len = rusp_my_u24(b + q);
          if (len >= 0xffffff) { rusp_my_stop_v = 5; return pos; }
          if (end - q < 4 + len) { rusp_my_need_v = q - pos + 4 + len; rusp_my_stop_v = 1; return pos; }
          q += 4 + len;
        }
        rusp_rr_names_begin(h);
        q = pos;
        for (intptr_t i = 0; i < total; i++) {
          intptr_t len = rusp_my_u24(b + q);
          seq = b[q + 3];
          const unsigned char *m = b + q + 4;
          if (i < n) {
            intptr_t p = 0, l = 0;
            for (int k = 0; k < 4; k++) {
              if (!rusp_my_lenenc(m, len, &p, &l) || p + l > len) { rusp_my_stop_v = 3; return pos; }
              p += l;
            }
            if (!rusp_my_lenenc(m, len, &p, &l) || p + l > len) { rusp_my_stop_v = 3; return pos; }
            if (rusp_rr_names_push(h, (const char *)m + p, l) != 0) { rusp_my_stop_v = 5; return pos; }
            p += l;
            if (!rusp_my_lenenc(m, len, &p, &l) || p + l > len) { rusp_my_stop_v = 3; return pos; }
            p += l;
            intptr_t fixed = 0;
            if (!rusp_my_lenenc(m, len, &p, &fixed)) p += 1;
            if (p + 9 > len) { rusp_my_stop_v = 3; return pos; }
            intptr_t cs = rusp_my_u16(m + p);
            intptr_t t = m[p + 6];
            intptr_t flags = rusp_my_u16(m + p + 7);
            if (rusp_rr_set_kind(h, i, t | (flags << 8), cs) != 0) { rusp_my_stop_v = 6; return pos; }
          }
          q += 4 + len;
        }
        rusp_my_same_v = rusp_rr_names_end(h);
        rusp_my_seq_v = seq;
        rusp_my_stop_v = 0;
        return q;
      }
      /* A DATE/DATETIME/TIMESTAMP value (len bytes at v) as text. */
      static int rusp_my_date(intptr_t h, const unsigned char *v, intptr_t len, int date_only) {
        char tmp[48];
        int k;
        if (len == 0) {
          k = snprintf(tmp, sizeof tmp, "%s", date_only ? "0000-00-00" : "0000-00-00 00:00:00");
        } else {
          if (len != 4 && len != 7 && len != 11) return -1;
          k = snprintf(tmp, sizeof tmp, "%04ld-%02u-%02u", rusp_my_u16(v), v[2], v[3]);
          if (!date_only) {
            unsigned hh = len >= 7 ? v[4] : 0, mi = len >= 7 ? v[5] : 0, se = len >= 7 ? v[6] : 0;
            k += snprintf(tmp + k, sizeof tmp - (size_t)k, " %02u:%02u:%02u", hh, mi, se);
            if (len >= 11) {
              uint32_t us = rusp_my_u32(v + 7);
              if (us != 0) k += snprintf(tmp + k, sizeof tmp - (size_t)k, ".%06u", us);
            }
          }
        }
        return rusp_my_text(h, tmp, k, 3) ? 1 : 0;
      }
      static int rusp_my_time(intptr_t h, const unsigned char *v, intptr_t len) {
        char tmp[64];
        int k;
        if (len == 0) {
          k = snprintf(tmp, sizeof tmp, "00:00:00");
        } else {
          if (len != 8 && len != 12) return -1;
          intptr_t hh = (intptr_t)rusp_my_u32(v + 1) * 24 + v[5];
          k = snprintf(tmp, sizeof tmp, "%s%02ld:%02u:%02u", v[0] == 1 ? "-" : "", hh, v[6], v[7]);
          if (len >= 12) {
            uint32_t us = rusp_my_u32(v + 8);
            if (us != 0) k += snprintf(tmp + k, sizeof tmp - (size_t)k, ".%06u", us);
          }
        }
        return rusp_my_text(h, tmp, k, 3) ? 1 : 0;
      }
      /* One binary row (packet payload m, len bytes, n columns): 1 added,
         0 malformed, -1 out of memory, -2 a value for Ruby. */
      static int rusp_my_row(intptr_t h, const unsigned char *m, intptr_t len, intptr_t n) {
        intptr_t nk = 0;
        const int64_t *kinds = rusp_rr_kinds(h, &nk);
        const int64_t *aux = rusp_rr_auxs(h);
        if (nk < n) return -2;
        intptr_t nb = (n + 7 + 2) / 8;
        if (1 + nb > len) return 0;
        for (intptr_t i = 0; i < n; i++) {
          if ((intptr_t)kinds[i] == 4) return -2; /* T_FLOAT: Ruby's rounding */
        }
        intptr_t p = 1 + nb;
        for (intptr_t i = 0; i < n; i++) {
          intptr_t bit = i + 2;
          if (m[1 + bit / 8] & (1 << (bit % 8))) {
            if (rusp_rr_add_null(h) != 0) return -1;
            continue;
          }
          intptr_t tf = (intptr_t)kinds[i];
          intptr_t t = tf & 255;
          int uns = ((tf >> 8) & 0x20) != 0;
          intptr_t r = 0;
          switch (t) {
            case 8: /* LONGLONG */
              if (p + 8 > len) return 0;
              r = rusp_rr_add_int(h, (intptr_t)rusp_my_i64(m + p)); p += 8; break;
            case 3: case 9: { /* LONG, INT24 */
              if (p + 4 > len) return 0;
              intptr_t v = (intptr_t)rusp_my_u32(m + p);
              if (!uns && v >= 0x80000000L) v -= 0x100000000L;
              r = rusp_rr_add_int(h, v); p += 4; break;
            }
            case 2: case 13: { /* SHORT, YEAR */
              if (p + 2 > len) return 0;
              intptr_t v = rusp_my_u16(m + p);
              if (!uns && v >= 0x8000 && t == 2) v -= 0x10000;
              r = rusp_rr_add_int(h, v); p += 2; break;
            }
            case 1: { /* TINY */
              if (p + 1 > len) return 0;
              intptr_t v = m[p];
              if (!uns && v >= 128) v -= 256;
              r = rusp_rr_add_int(h, v); p += 1; break;
            }
            case 5: { /* DOUBLE */
              if (p + 8 > len) return 0;
              double d; int64_t bits = rusp_my_i64(m + p);
              memcpy(&d, &bits, sizeof d);
              r = rusp_rr_add_dbl(h, d); p += 8; break;
            }
            case 10: case 12: case 7: { /* DATE, DATETIME, TIMESTAMP */
              if (p + 1 > len) return 0;
              intptr_t dl = m[p];
              if (p + 1 + dl > len) return 0;
              int ok = rusp_my_date(h, m + p + 1, dl, t == 10);
              if (ok < 0) return 0;
              if (!ok) return -1;
              p += 1 + dl; break;
            }
            case 11: { /* TIME */
              if (p + 1 > len) return 0;
              intptr_t dl = m[p];
              if (p + 1 + dl > len) return 0;
              int ok = rusp_my_time(h, m + p + 1, dl);
              if (ok < 0) return 0;
              if (!ok) return -1;
              p += 1 + dl; break;
            }
            default: {
              intptr_t l = 0;
              if (!rusp_my_lenenc(m, len, &p, &l) || p + l > len) return 0;
              const char *v = (const char *)m + p;
              int k = 3;
              if (t == 0 || t == 246) { /* DECIMAL: per value */
                k = memchr(v, '.', (size_t)l) ? 2 : 1;
              } else if (t == 16) {
                k = 4; /* BIT */
              } else if (t == 249 || t == 250 || t == 251 || t == 252 || t == 253 || t == 254 || t == 15 || t == 255) {
                k = aux[i] == 63 ? 4 : 3;
              }
              if (!rusp_my_text(h, v, l, k)) return -1;
              p += l;
            }
          }
          if (r != 0) return -1;
        }
        rusp_rr_row_done(h);
        return 1;
      }
      /* Binary rows in buf[pos, end) into store h, up to the packet that
         ends them; answers the position after the last packet consumed. */
      intptr_t rusp_my_rows(intptr_t h, const char *buf, intptr_t pos, intptr_t end, intptr_t n) {
        const unsigned char *b = (const unsigned char *)buf;
        for (;;) {
          if (end - pos < 4) { rusp_my_need_v = 4; rusp_my_stop_v = 1; return pos; }
          intptr_t len = rusp_my_u24(b + pos);
          if (len >= 0xffffff) { rusp_my_stop_v = 4; return pos; }
          if (end - pos < 4 + len) { rusp_my_need_v = 4 + len; rusp_my_stop_v = 1; return pos; }
          const unsigned char *m = b + pos + 4;
          if (len > 0 && m[0] == 0xfe && len < 0xffffff) {
            /* the EOF (or, with CLIENT_DEPRECATE_EOF, OK) that ends the
               rows: its status (and an OK's counts), as eof_status reads it */
            rusp_my_eofkind_v = 0;
            if (len >= 7 && len != 5) {
              intptr_t p = 1, ch = 0, id = 0;
              if (!rusp_my_lenenc(m, len, &p, &ch) || !rusp_my_lenenc(m, len, &p, &id) || p + 2 > len) {
                rusp_my_stop_v = 4; return pos;
              }
              rusp_my_changes_v = ch; rusp_my_lastid_v = id; rusp_my_status_v = rusp_my_u16(m + p);
              rusp_my_eofkind_v = 2;
            } else if (len >= 5) {
              rusp_my_status_v = rusp_my_u16(m + 3);
              rusp_my_eofkind_v = 1;
            }
            rusp_my_seq_v = b[pos + 3];
            rusp_my_stop_v = 2;
            return pos + 4 + len;
          }
          if (len == 0 || m[0] == 0xff) { rusp_my_stop_v = 4; return pos; }
          int r = rusp_my_row(h, m, len, n);
          if (r == -2) { rusp_my_stop_v = 5; return pos; }
          if (r <= 0) { rusp_my_stop_v = r == 0 ? 3 : 6; return pos; }
          rusp_my_seq_v = b[pos + 3];
          pos += 4 + len;
        }
      }
      intptr_t rusp_my_stop(void) { return rusp_my_stop_v; }
      intptr_t rusp_my_need(void) { return rusp_my_need_v; }
      intptr_t rusp_my_seq(void) { return rusp_my_seq_v; }
      intptr_t rusp_my_same(void) { return rusp_my_same_v; }
      intptr_t rusp_my_eofkind(void) { return rusp_my_eofkind_v; }
      intptr_t rusp_my_status(void) { return rusp_my_status_v; }
      intptr_t rusp_my_changes(void) { return rusp_my_changes_v; }
      intptr_t rusp_my_lastid(void) { return rusp_my_lastid_v; }
    C

    ffi_func :rusp_my_cols, [:long, :str, :long, :long, :long, :long], :long
    ffi_func :rusp_my_rows, [:long, :str, :long, :long, :long], :long
    ffi_func :rusp_my_stop, [], :long
    ffi_func :rusp_my_need, [], :long
    ffi_func :rusp_my_seq, [], :long
    ffi_func :rusp_my_same, [], :long
    ffi_func :rusp_my_eofkind, [], :long
    ffi_func :rusp_my_status, [], :long
    ffi_func :rusp_my_changes, [], :long
    ffi_func :rusp_my_lastid, [], :long
  end

  module MySQL
    # Capability flags.
    CLIENT_LONG_PASSWORD = 0x1
    CLIENT_FOUND_ROWS = 0x2
    CLIENT_LONG_FLAG = 0x4
    CLIENT_CONNECT_WITH_DB = 0x8
    CLIENT_PROTOCOL_41 = 0x200
    CLIENT_SSL = 0x800
    CLIENT_TRANSACTIONS = 0x2000
    CLIENT_SECURE_CONNECTION = 0x8000
    CLIENT_MULTI_STATEMENTS = 0x10000
    CLIENT_MULTI_RESULTS = 0x20000
    CLIENT_PS_MULTI_RESULTS = 0x40000
    CLIENT_PLUGIN_AUTH = 0x80000
    CLIENT_PLUGIN_AUTH_LENENC = 0x200000
    CLIENT_DEPRECATE_EOF = 0x1000000

    SERVER_STATUS_IN_TRANS = 0x1
    SERVER_MORE_RESULTS = 0x8

    # Column types.
    T_DECIMAL = 0
    T_TINY = 1
    T_SHORT = 2
    T_LONG = 3
    T_FLOAT = 4
    T_DOUBLE = 5
    T_NULL = 6
    T_TIMESTAMP = 7
    T_LONGLONG = 8
    T_INT24 = 9
    T_DATE = 10
    T_TIME = 11
    T_DATETIME = 12
    T_YEAR = 13
    T_VARCHAR = 15
    T_BIT = 16
    T_JSON = 245
    T_NEWDECIMAL = 246
    T_BLOB = 252
    T_VAR_STRING = 253
    T_STRING = 254
    UNSIGNED_FLAG = 0x20
    BINARY_CHARSET = 63

    SQL_MODE = "ANSI_QUOTES,PIPES_AS_CONCAT,NO_BACKSLASH_ESCAPES,STRICT_ALL_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE," \
               "ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION"

    # The Rusp exception for an ERR packet.
    #: (Integer, String, String) -> ActiveRecord::StatementInvalid
    def self.error_for(code, state, msg)
      e = case code
          when 1062, 1586, 1022 then RecordNotUnique.new(msg, code)
          when 1048, 1364 then NotNullViolation.new(msg, code)
          when 1451, 1452, 1216, 1217 then InvalidForeignKey.new(msg, code)
          when 3819 then CheckViolation.new(msg, code)
          when 1213 then Deadlocked.new(msg, code)
          when 1205 then LockWaitTimeout.new(msg, code)
          when 1406 then ValueTooLong.new(msg, code)
          when 1264, 1690 then ValueOutOfRange.new(msg, code)
          when 3024, 1317 then QueryCanceled.new(msg, code)
          else SQLError.new(msg, code)
          end
      e.sql_state = state
      e
    end

    # The cell type for a column of type `t`, flags and charset.
    #: (Integer, Integer) -> Integer
    def self.cell_type(t, charset)
      case t
      when T_TINY, T_SHORT, T_LONG, T_LONGLONG, T_INT24, T_YEAR then SQLite::INTEGER
      when T_FLOAT, T_DOUBLE then SQLite::FLOAT
      when T_DECIMAL, T_NEWDECIMAL then -1 # per value: INTEGER or FLOAT
      when T_JSON then SQLite::TEXT
      when T_BIT then SQLite::BLOB
      when 249, 250, 251, T_BLOB, T_VAR_STRING, T_STRING, T_VARCHAR, 255
        charset == BINARY_CHARSET ? SQLite::BLOB : SQLite::TEXT
      else SQLite::TEXT
      end
    end

    #: (Integer) -> String
    def self.lenenc_int(n)
      return n.chr.b if n < 251
      return 0xfc.chr.b + Wire.le(n, 2) if n < 65536
      return 0xfd.chr.b + Wire.le(n, 3) if n < 16777216
      0xfe.chr.b + Wire.le(n, 8)
    end

    #: (String) -> String
    def self.lenenc_str(s)
      MySQL.lenenc_int(s.bytesize) + s.b
    end

    # mysql_native_password: SHA1(pw) XOR SHA1(scramble + SHA1(SHA1(pw))).
    #: (String, String) -> String
    def self.native_auth(password, scramble)
      return "".b if password.empty?
      h1 = Digest::SHA1.digest(password)
      h2 = Digest::SHA1.digest(h1)
      Wire.xor(h1, Digest::SHA1.digest(scramble.b + h2))
    end

    # caching_sha2_password: SHA256(pw) XOR SHA256(SHA256(SHA256(pw)) + scramble).
    #: (String, String) -> String
    def self.sha2_auth(password, scramble)
      return "".b if password.empty?
      h1 = Digest::SHA256.digest(password)
      h2 = Digest::SHA256.digest(h1)
      Wire.xor(h1, Digest::SHA256.digest(h2 + scramble.b))
    end

    # A binary-protocol DATE/DATETIME/TIMESTAMP value at b[p] (its length
    # byte first) as "YYYY-MM-DD[ HH:MM:SS[.ffffff]]".
    #: (String, Integer, Integer, bool) -> String
    def self.date_text(b, p, len, date_only)
      return date_only ? "0000-00-00" : "0000-00-00 00:00:00" if len == 0
      y = Wire.u16le(b, p)
      s = y.to_s.rjust(4, "0") + "-" + b.getbyte(p + 2).to_i.to_s.rjust(2, "0") + "-" + b.getbyte(p + 3).to_i.to_s.rjust(2, "0")
      return s if date_only
      h = len >= 7 ? b.getbyte(p + 4).to_i : 0
      mi = len >= 7 ? b.getbyte(p + 5).to_i : 0
      se = len >= 7 ? b.getbyte(p + 6).to_i : 0
      s = s + " " + h.to_s.rjust(2, "0") + ":" + mi.to_s.rjust(2, "0") + ":" + se.to_s.rjust(2, "0")
      if len >= 11
        us = Wire.u32le(b, p + 7)
        s = s + "." + us.to_s.rjust(6, "0") if us != 0
      end
      s
    end

    # A binary-protocol TIME value as "[-]HH:MM:SS[.ffffff]".
    #: (String, Integer, Integer) -> String
    def self.time_text(b, p, len)
      return "00:00:00" if len == 0
      neg = b.getbyte(p).to_i == 1
      days = Wire.u32le(b, p + 1)
      h = days * 24 + b.getbyte(p + 5).to_i
      s = (neg ? "-" : "") + h.to_s.rjust(2, "0") + ":" + b.getbyte(p + 6).to_i.to_s.rjust(2, "0") + ":" + b.getbyte(p + 7).to_i.to_s.rjust(2, "0")
      if len >= 12
        us = Wire.u32le(b, p + 8)
        s = s + "." + us.to_s.rjust(6, "0") if us != 0
      end
      s
    end

    # MySQL's COLUMN_TYPE as Rusp's column type names.
    #: (String) -> String
    def self.rusp_type(t)
      return "BOOLEAN" if t == "tinyint(1)"
      return "INTEGER" if t.match?(/\A(tiny|small|medium|big)?int\b/)
      return "REAL" if t.match?(/\A(double|float|decimal|numeric|real)\b/)
      return "BLOB" if t.match?(/\A(tiny|medium|long)?blob\z|\A(var)?binary/)
      return "varchar(" + t[8..].to_s.delete(")") + ")" if t.start_with?("varchar(")
      return "datetime" if t.start_with?("datetime") || t.start_with?("timestamp")
      return "date" if t == "date"
      return "time" if t.start_with?("time")
      return "json" if t == "json"
      return "TEXT" if t.match?(/\A(tiny|medium|long)?text\z/)
      t
    end

    class Connection < RemoteBase
      # @rbs @sock: Rusp::DBSocket
      # @rbs @pkt: String

      #: (Rusp::DBConfig) -> void
      def initialize(cfg)
        super(cfg)
        @seq = 0
        @pkt = "".b
        @status = 0
        @thread_id = 0
        @unix = false
        @tls = false
        @sock = DBSocket.new(-1, 1000)
        # parked requests' executions in flight at once (RemoteBase#run_pipelined;
        # see pipe_ok? for why more than one is allowed)
        @pipe_max = (ENV["RUSP_MYSQL_PIPELINE"] || "8").to_i
        connect_now
      end

      #: () -> Integer
      def kind
        2
      end

      def adapter_name
        "Mysql2"
      end

      def thread_id
        @thread_id
      end

      # ---- packets --------------------------------------------------------

      # One packet's payload into @pkt (packets of 16 MB and more are joined).
      #: () -> String
      def read_packet
        out = nil
        while true
          @sock.fill_to(4)
          b = @sock.inbuf
          p = @sock.rpos
          len = Wire.u24le(b, p)
          @seq = (b.getbyte(p + 3).to_i + 1) & 255
          @sock.skip_bytes(4)
          part = len > 0 ? @sock.take_bytes(len) : "".b
          if out.nil?
            out = part
          else
            out << part
          end
          break if len < 0xffffff
        end
        @pkt = out
        out
      end

      #: (String) -> void
      def write_packet(payload)
        data = "".b
        off = 0
        n = payload.bytesize
        while true
          chunk = n - off > 0xffffff ? 0xffffff : n - off
          data << Wire.le(chunk, 3) << (@seq & 255).chr
          data << payload.byteslice(off, chunk).to_s if chunk > 0
          @seq = (@seq + 1) & 255
          off += chunk
          break if chunk < 0xffffff
        end
        @sock.send_bytes(data)
        nil
      end

      # A new command: sequence ids restart at 0.
      #: (Integer, String) -> void
      def command(cmd, arg)
        @seq = 0
        n = arg.bytesize + 1
        if n < 0xffffff
          # one packet: the header (length, sequence 0) then the command
          data = Wire.le(n, 4)
          data << cmd.chr << (arg.encoding == Encoding::BINARY ? arg : arg.b)
          @seq = 1
          @sock.send_bytes(data)
          return nil
        end
        write_packet(cmd.chr.b + arg.b)
        nil
      end

      #: () -> ActiveRecord::StatementInvalid
      def err_packet
        pk = @pkt
        code = Wire.u16le(pk, 1)
        state = ""
        msg = ""
        if pk.getbyte(3).to_i == 35 # '#'
          state = pk.byteslice(4, 5).to_s
          msg = pk.byteslice(9, pk.bytesize - 9).to_s
        else
          msg = pk.byteslice(3, pk.bytesize - 3).to_s
        end
        MySQL.error_for(code, Wire.utf8(state.dup), Wire.utf8(msg.dup))
      end

      # A length-encoded integer at @pkt[p]; @lp is set past it.
      #: (String, Integer) -> Integer
      def lenenc_at(b, p)
        c = b.getbyte(p).to_i
        if c < 251
          @lp = p + 1
          return c
        end
        if c == 0xfc
          @lp = p + 3
          return Wire.u16le(b, p + 1)
        end
        if c == 0xfd
          @lp = p + 4
          return Wire.u24le(b, p + 1)
        end
        if c == 0xfe
          @lp = p + 9
          return Wire.i64le(b, p + 1)
        end
        @lp = p + 1
        -1 # 0xfb: NULL
      end

      # The OK packet in @pkt: affected rows, insert id, status.
      #: () -> void
      def ok_packet
        b = @pkt
        @changes = lenenc_at(b, 1)
        id = lenenc_at(b, @lp)
        @last_id = id if id > 0
        @status = Wire.u16le(b, @lp)
        @in_txn = (@status & SERVER_STATUS_IN_TRANS) != 0
        nil
      end

      # EOF (or, with CLIENT_DEPRECATE_EOF, the OK that ends a result set).
      #: () -> bool
      def eof_packet?
        @pkt.getbyte(0).to_i == 0xfe && @pkt.bytesize < 0xffffff
      end

      #: () -> void
      def eof_status
        b = @pkt
        if b.bytesize >= 7 && b.bytesize != 5
          ok_packet
        elsif b.bytesize >= 5
          @status = Wire.u16le(b, 3)
          @in_txn = (@status & SERVER_STATUS_IN_TRANS) != 0
        end
        nil
      end

      # ---- connection -----------------------------------------------------

      #: () -> void
      def connect_now
        c = @config
        port = c.port > 0 ? c.port : 3306
        host = c.host
        unix = ""
        if !c.socket.empty?
          unix = c.socket
        elsif host.empty? || host == "localhost"
          # as libmysqlclient: localhost means the default socket when one exists
          sock = ENV["MYSQL_UNIX_PORT"] || "/tmp/mysql.sock"
          if host == "localhost" && File.exist?(sock) && c.port == 0
            unix = sock
          else
            host = "127.0.0.1"
          end
        end
        @unix = !unix.empty?
        @sock = DBSocket.open_to(host, port, unix, c.connect_timeout * 1000)
        handshake(c)
        @sock.timeout_ms = c.read_timeout * 1000
        mode_sql = c.variables["sql_mode"] || SQL_MODE
        # Quoting relies on these two (' doubled, \ literal, "x" an
        # identifier): a configured sql_mode keeps them.
        mode_sql += ",NO_BACKSLASH_ESCAPES" unless mode_sql.upcase.include?("NO_BACKSLASH_ESCAPES")
        mode_sql += ",ANSI_QUOTES" unless mode_sql.upcase.include?("ANSI_QUOTES")
        exec("SET NAMES utf8mb4, sql_mode = '" + mode_sql.gsub("'", "''") + "', time_zone = '+00:00'")
        set_multi(false) # see $rusp_sql_multi
        c.variables.each do |k, v|
          next if k == "get_server_public_key"
          next if k == "sslca" || k == "ssl_ca" || k == "sslrootcert" || k == "sslcert" || k == "sslkey" || k == "sslverify" # (client-side TLS settings)
          next if k == "sql_mode" || k == "pool" || k == "timeout" || k == "reconnect" || k == "prepared_statements" || k == "flags" || k == "collation"
          exec("SET SESSION " + k + " = " + (v.match?(/\A-?\d+\z/) ? v : "'" + v.gsub("'", "''") + "'"))
        end
        nil
      end

      #: (Rusp::DBConfig) -> void
      def handshake(c)
        pk = read_packet
        if pk.getbyte(0).to_i == 0xff
          raise ConnectionNotEstablished, "MySQL: " + err_packet.message
        end
        raise ConnectionNotEstablished, "MySQL: unsupported protocol version #{pk.getbyte(0)}" unless pk.getbyte(0).to_i == 10
        ver = Wire.cstr(pk, 1)
        @server_version = Wire.utf8(ver.dup)
        p = 1 + ver.bytesize + 1
        @thread_id = Wire.u32le(pk, p)
        p += 4
        scramble = pk.byteslice(p, 8).to_s
        p += 9
        caps = Wire.u16le(pk, p)
        p += 2
        p += 1 # charset
        p += 2 # status
        caps |= Wire.u16le(pk, p) << 16
        p += 2
        alen = pk.getbyte(p).to_i
        p += 1 + 10
        if (caps & CLIENT_SECURE_CONNECTION) != 0
          n = alen - 8
          n = 13 if n < 13
          scramble = scramble + pk.byteslice(p, n - 1).to_s
          p += n
        end
        plugin = (caps & CLIENT_PLUGIN_AUTH) != 0 ? Wire.cstr(pk, p) : "mysql_native_password"
        plugin = Wire.utf8(plugin.dup)
        flags = CLIENT_LONG_PASSWORD | CLIENT_FOUND_ROWS | CLIENT_LONG_FLAG | CLIENT_PROTOCOL_41 | CLIENT_TRANSACTIONS |
                CLIENT_SECURE_CONNECTION | CLIENT_MULTI_STATEMENTS | CLIENT_MULTI_RESULTS | CLIENT_PS_MULTI_RESULTS |
                CLIENT_PLUGIN_AUTH | CLIENT_PLUGIN_AUTH_LENENC
        flags |= CLIENT_DEPRECATE_EOF if (caps & CLIENT_DEPRECATE_EOF) != 0
        flags |= CLIENT_CONNECT_WITH_DB unless c.database.empty?
        # ssl_mode PREFERRED, REQUIRED, VERIFY_CA, VERIFY_IDENTITY: an
        # SSLRequest, then the handshake, then the login over TLS
        # (rusp/db_tls; never over a Unix socket). A mode that asks for TLS
        # from a server without it fails; only PREFERRED goes on in clear.
        mode = c.sslmode.downcase
        if !@unix && !mode.empty? && mode != "disabled" && mode != "disable"
          rootcert = (c.variables["sslca"] || c.variables["ssl_ca"] || c.variables["sslrootcert"]).to_s
          verify = Rusp.db_tls_verify(mode, rootcert)
          if (caps & CLIENT_SSL) != 0
            flags |= CLIENT_SSL
            write_packet(Wire.le(flags, 4) + Wire.le(16777216, 4) + 255.chr + ("\0" * 23).b)
            name = c.host.empty? ? "localhost" : c.host
            @sock = Rusp.db_tls_wrap(@sock, name, verify, rootcert, c.connect_timeout * 1000, "")
            @tls = @sock.tls?
            @pipe_max = 0 if @tls # (see rusp/db_tls: no pipelining over TLS)
          elsif mode != "preferred" && mode != "prefer"
            @sock.shut
            raise ConnectionNotEstablished, "ssl_mode=#{mode}: the MySQL server does not accept TLS connections"
          end
        end
        @deprecate_eof = (flags & CLIENT_DEPRECATE_EOF) != 0
        @get_key = c.variables["get_server_public_key"] == "true"
        user = c.username.empty? ? "root" : c.username
        auth = plugin == "caching_sha2_password" ? MySQL.sha2_auth(c.password, scramble) : MySQL.native_auth(c.password, scramble)
        resp = "".b
        resp << Wire.le(flags, 4) << Wire.le(16777216, 4) << 255.chr << ("\0" * 23).b
        resp << user.b << 0.chr
        resp << MySQL.lenenc_str(auth)
        resp << c.database.b << 0.chr unless c.database.empty?
        resp << plugin.b << 0.chr
        write_packet(resp)
        authenticate(c, plugin, scramble)
        nil
      end

      #: (Rusp::DBConfig, String, String) -> void
      def authenticate(c, first_plugin, first_scramble)
        plugin = first_plugin
        scramble = first_scramble
        while true
          pk = read_packet
          h = pk.getbyte(0).to_i
          case h
          when 0x00
            ok_packet
            return nil
          when 0xff
            e = err_packet
            raise NoDatabaseError.new("MySQL: " + e.message) if e.code == 1049
            raise ConnectionNotEstablished.new("MySQL: " + e.message)
          when 0xfe # AuthSwitchRequest
            plugin = Wire.utf8(Wire.cstr(pk, 1).dup)
            data = pk.byteslice(plugin.bytesize + 2, pk.bytesize - plugin.bytesize - 2).to_s
            data = data.byteslice(0, data.bytesize - 1).to_s if data.end_with?("\0")
            scramble = data
            case plugin
            when "mysql_native_password" then write_packet(MySQL.native_auth(c.password, scramble))
            when "caching_sha2_password" then write_packet(MySQL.sha2_auth(c.password, scramble))
            when "mysql_clear_password"
              raise ConnectionNotEstablished, "MySQL: refusing to send a cleartext password over TCP" unless @unix || @tls
              write_packet(c.password.b + 0.chr)
            else
              raise ConnectionNotEstablished, "MySQL: unsupported authentication plugin #{plugin}"
            end
          when 0x01 # AuthMoreData (caching_sha2_password)
            st = pk.getbyte(1).to_i
            if st == 3
              next # fast auth succeeded; the OK follows
            elsif st == 4
              full_auth(c.password, scramble)
            else
              raise ConnectionNotEstablished, "MySQL: unexpected authentication data"
            end
          else
            raise ConnectionNotEstablished, "MySQL: unexpected packet during authentication"
          end
        end
      end

      # caching_sha2_password's full authentication: the password in clear
      # over a Unix socket or TLS; over plain TCP, encrypted with the
      # server's RSA key.
      #: (String, String) -> void
      def full_auth(password, scramble)
        if @unix || @tls
          write_packet(password.b + 0.chr)
          return nil
        end
        # The key comes over the same unauthenticated connection: a man in
        # the middle could hand over his own and decrypt the password. Only
        # with get_server_public_key: true (as libmysqlclient), else use a
        # Unix socket or a cached login.
        unless @get_key
          raise ConnectionNotEstablished, "MySQL: the server wants caching_sha2_password full authentication over TCP; " \
                                          "set get_server_public_key: true to trust the key it sends (or use a Unix socket)"
        end
        write_packet(2.chr.b) # request the public key
        pk = read_packet
        raise ConnectionNotEstablished, "MySQL: " + err_packet.message if pk.getbyte(0).to_i == 0xff
        pem = pk.byteslice(1, pk.bytesize - 1).to_s
        plain = Wire.xor(password.b + 0.chr, scramble.b)
        write_packet(RSA.encrypt_oaep_pem(pem, plain))
        nil
      end

      #: () -> bool
      def alive?
        return true unless @pending.empty? # (answers in flight are not a hang-up)
        @sock.alive?
      end

      #: () -> bool
      def usable?
        @sock.open?
      end

      #: () -> void
      def abandon
        pipe_close
        @sock.shut
        nil
      end

      #: () -> void
      def shut
        pipe_close
        if @sock.open?
          begin
            command(0x01, "")
          rescue ConnectionNotEstablished
            nil
          end
        end
        @sock.shut
        nil
      end

      # ---- statements -----------------------------------------------------

      #: (String) -> String
      def translate(sql)
        s = SQLText.dialect(sql, 2)
        s = s.sub(/\s+DEFAULT\s+VALUES\s*\z/i, " () VALUES ()") if s.match?(/\AINSERT\s/i) && s.match?(/DEFAULT\s+VALUES\s*\z/i)
        s
      end

      # RETURNING (which MySQL lacks): the statement runs without it and the
      # returned columns are fetched by id afterwards (plain INSERTs).
      #: (String) -> Array[String]
      def returning_split(q)
        m = q.match(/\A(.*)\sRETURNING\s+(.+)\z/im)
        return [q, ""] if m.nil?
        [m[1].to_s, m[2].to_s]
      end

      #: (Rusp::SQLite::Statement) -> void
      def forget_statement(st)
        return nil unless st.rready && st.rid > 0 && @sock.open?
        drain_pipeline unless @pending.empty?
        command(0x19, Wire.le(st.rid, 4)) # COM_STMT_CLOSE: no response
        st.rready = false
        nil
      end

      #: () -> void
      def clear_statements
        @stmts.each_value { |s| forget_statement(s) if s.rready }
        super
        nil
      end

      # Reads column definitions into names/types/charsets.
      #: (Integer, Array[String], Array[Integer], Array[Integer]) -> void
      def read_columns(n, names, types, charsets)
        i = 0
        while i < n
          b = read_packet
          p = 0
          4.times do
            l = lenenc_at(b, p)
            p = @lp + (l > 0 ? l : 0)
          end
          l = lenenc_at(b, p) # name
          names << Wire.utf8(b.byteslice(@lp, l).to_s)
          p = @lp + l
          l = lenenc_at(b, p) # org_name
          p = @lp + l
          p = lenenc_at(b, p) >= 0 ? @lp : p + 1 # fixed-length fields
          cs = Wire.u16le(b, p)
          t = b.getbyte(p + 6).to_i
          flags = Wire.u16le(b, p + 7)
          types << (t | (flags << 8))
          charsets << cs
          i += 1
        end
        read_packet unless @deprecate_eof
        nil
      end

      # COM_STMT_PREPARE, once per statement and connection.
      #: (Rusp::SQLite::Statement, String) -> void
      def describe(st, q)
        command(0x16, q)
        pk = read_packet
        raise err_packet if pk.getbyte(0).to_i == 0xff
        id = Wire.u32le(pk, 1)
        ncols = Wire.u16le(pk, 5)
        nparams = Wire.u16le(pk, 7)
        pn = [""]
        pn.clear
        pt = [0]
        pt.clear
        pc = [0]
        pc.clear
        read_columns(nparams, pn, pt, pc) if nparams > 0
        names = [""]
        names.clear
        ct = st.rctypes
        ct.clear
        cf = st.rcflags
        cf.clear
        read_columns(ncols, names, ct, cf) if ncols > 0
        st.rid = id
        st.rnparams = nparams
        st.remote_columns(names)
        st.rready = true
        nil
      end

      #: (Rusp::SQLite::Statement, Array[untyped]) -> void
      def run_direct(st, binds)
        run_inner(st, binds)
      rescue SQLError => e
        # CREATE INDEX IF NOT EXISTS (translated): the index is there
        raise unless e.code == 1061 && st.rtranslated.end_with?("/*rusp:ifne*/")
        nil
      end

      #: (Rusp::SQLite::Statement, Array[untyped]) -> void
      def run_inner(st, binds)
        parts = returning_split(st.rtranslated)
        q = parts[0]
        ret = parts[1]
        st.remote_begin
        if binds.empty?
          if $rusp_sql_multi && q.include?(";")
            set_multi(true)
            begin
              query_into(st, q)
            ensure
              set_multi(false)
            end
          else
            query_into(st, q)
          end
        else
          unless st.rready
            begin
              describe(st, q)
            rescue SQLError => e
              raise unless e.code == 1295 # not preparable: the text protocol
              query_into(st, MySQL.interpolate(q, binds))
              return returning_rows(st, q, ret)
            end
          end
          execute_prepared(st, binds)
        end
        returning_rows(st, q, ret)
        h = q.lstrip[0, 6].to_s.upcase
        if h.start_with?("CREATE") || h.start_with?("ALTER") || h.start_with?("DROP") || h.start_with?("RENAME") || h.start_with?("TRUNCA")
          clear_statements
          forget_tables
        end
        nil
      end

      # RETURNING emulated after an INSERT: the ids it made (consecutive in
      # one statement), and any other columns read back by id.
      #: (Rusp::SQLite::Statement, String, String) -> void
      def returning_rows(st, q, ret)
        return nil if ret.empty?
        st.remote_begin
        return nil unless q.match?(/\AINSERT\s/i) && @changes > 0 && @last_id > 0
        cols = ret.split(",").map { |c| c.strip }
        n = @changes
        if q.match?(/ON DUPLICATE KEY/i)
          # one row upserted: its id (the update sets LAST_INSERT_ID(id));
          # several: an upsert's insert id says nothing about updated rows
          v = q.index(/\sVALUES\s/i)
          tail = v.nil? ? "" : q[v..].to_s.sub(/\sAS excluded\s.*\z/im, "")
          return nil if tail.match?(/\)\s*,\s*\(/)
          n = 1
        end
        if cols.size == 1 && cols[0].delete("\"").delete("`") == "id"
          st.remote_columns(["id"])
          i = 0
          while i < n
            st.remote_int_cell(@last_id + i)
            st.remote_row_done
            i += 1
          end
          return nil
        end
        m = q.match(/\AINSERT\s+(IGNORE\s+)?INTO\s+("?[\w.]+"?)/i)
        return nil if m.nil?
        first = @last_id
        query_into(st, "SELECT " + ret + " FROM " + m[2].to_s + " WHERE \"id\" >= " + first.to_s + " AND \"id\" < " + (first + n).to_s + " ORDER BY \"id\"")
        nil
      end

      # COM_QUERY with the text protocol (the last result set kept).
      #: (Rusp::SQLite::Statement, String) -> void
      def query_into(st, q)
        command(0x03, q)
        err = nil
        while true
          pk = read_packet
          h = pk.getbyte(0).to_i
          if h == 0x00
            ok_packet
          elsif h == 0xff
            err = err_packet if err.nil?
            break
          else
            st.remote_begin
            n = lenenc_at(pk, 0)
            names = [""]
            names.clear
            ct = st.rctypes
            ct.clear
            cf = st.rcflags
            cf.clear
            read_columns(n, names, ct, cf)
            st.remote_columns(names)
            read_text_rows(st, n)
          end
          break if (@status & SERVER_MORE_RESULTS) == 0
        end
        raise err if err
        nil
      end

      #: (Rusp::SQLite::Statement, Integer) -> void
      def read_text_rows(st, n)
        ct = st.rctypes
        cf = st.rcflags
        while true
          b = read_packet
          if eof_packet?
            eof_status
            return nil
          end
          raise err_packet if b.getbyte(0).to_i == 0xff
          p = 0
          i = 0
          while i < n
            if b.getbyte(p).to_i == 0xfb
              st.remote_null_cell
              p += 1
            else
              l = lenenc_at(b, p)
              v = b.byteslice(@lp, l).to_s
              p = @lp + l
              t = ct[i] & 255
              k = MySQL.cell_type(t, cf[i])
              if k == SQLite::TEXT
                # DATETIME(6) as the binary protocol has it: no .000000
                v = v.byteslice(0, v.bytesize - 7).to_s if (t == T_DATETIME || t == T_TIMESTAMP || t == T_TIME) && v.end_with?(".000000")
                st.remote_cell(Wire.utf8(v), SQLite::TEXT)
              elsif k == -1
                st.remote_cell(v, v.include?(".") ? SQLite::FLOAT : SQLite::INTEGER)
              else
                st.remote_cell(v, k)
              end
            end
            i += 1
          end
          st.remote_row_done
        end
      end

      # COM_STMT_EXECUTE with typed parameters; binary rows.
      #: (Rusp::SQLite::Statement, Array[untyped]) -> void
      def execute_prepared(st, binds)
        send_execute(st, binds)
        pk = read_packet
        h = pk.getbyte(0).to_i
        if h == 0x00
          ok_packet
          drain_more
          return nil
        end
        raise err_packet if h == 0xff
        ncols = lenenc_at(pk, 0)
        binary_columns(st, ncols)
        read_binary_rows(st, ncols)
        drain_more
        nil
      end

      # COM_STMT_EXECUTE (nothing read).
      #: (Rusp::SQLite::Statement, Array[untyped]) -> void
      def send_execute(st, binds)
        n = st.rnparams
        if binds.size != n
          raise SQLError.new("MySQL: the statement takes #{n} bind values, #{binds.size} given: #{st.sql[0, 200]}", 25)
        end
        arg = "".b
        arg << Wire.le(st.rid, 4) << 0.chr << Wire.le(1, 4)
        if n > 0
          bitmap = Array.new((n + 7) / 8, 0)
          types = "".b
          vals = "".b
          i = 0
          while i < n
            v = binds[i]
            if v.nil?
              bitmap[i / 8] = bitmap[i / 8] | (1 << (i % 8))
              types << T_NULL.chr << 0.chr
            elsif v == true || v == false
              types << T_LONGLONG.chr << 0.chr
              vals << Wire.le(v == true ? 1 : 0, 8)
            elsif v.is_a?(Integer)
              types << T_LONGLONG.chr << 0.chr
              vals << Wire.le(v, 8)
            elsif v.is_a?(Float)
              types << T_DOUBLE.chr << 0.chr
              vals << [v].pack("E").b
            elsif v.is_a?(String)
              if v.encoding == Encoding::BINARY && !v.ascii_only?
                types << T_BLOB.chr << 0.chr
              else
                types << T_VAR_STRING.chr << 0.chr
              end
              vals << MySQL.lenenc_str(v)
            elsif v.is_a?(Time)
              types << T_VAR_STRING.chr << 0.chr
              vals << MySQL.lenenc_str(v.utc.strftime("%Y-%m-%d %H:%M:%S"))
            else
              types << T_VAR_STRING.chr << 0.chr
              vals << MySQL.lenenc_str(v.to_s)
            end
            i += 1
          end
          bitmap.each { |x| arg << x.chr }
          arg << 1.chr << types << vals
        end
        command(0x17, arg)
        nil
      end

      # ---- the pipeline (RemoteBase#run_pipelined) --------------------------
      #
      # The classic protocol is one command, then its answer; the server
      # reads the next command from the socket only after it has written
      # the answer, so commands sent ahead simply wait in the socket and
      # the answers come back in the order sent (MariaDB's connectors
      # pipeline the same way). Unlike PostgreSQL there is no Sync: an
      # error answers only its own command, so nothing is skipped. What is
      # pipelined is limited to what cannot change the session or answer
      # more than one result: COM_STMT_EXECUTE of an already prepared
      # SELECT/INSERT/UPDATE/DELETE outside a transaction, without the
      # emulated RETURNING. The commands are small, so the client never
      # blocks writing while the server waits for it to read.

      #: (Rusp::SQLite::Statement, Array[untyped]) -> bool
      def pipe_ok?(st, binds)
        k = st.rpipe
        if k < 0
          q = st.rtranslated
          h = q.lstrip[0, 6].to_s.upcase
          k = (h == "SELECT" || h == "INSERT" || h == "UPDATE" || h == "DELETE") && returning_split(q)[1].empty? ? 1 : 0
          st.rpipe = k
        end
        k == 1 && !binds.empty?
      end

      #: (Rusp::SQLite::Statement, Array[untyped]) -> void
      def send_pipelined(st, binds)
        send_execute(st, binds)
      end

      #: (Rusp::SQLite::Statement) -> void
      def prepare_remote(st)
        describe(st, st.rtranslated)
      rescue SQLError => e
        raise unless e.code == 1295 # not preparable: runs directly (text protocol)
        st.rpipe = 0
        nil
      end

      #: () -> Integer
      def socket_fd
        @sock.fd
      end

      # A whole packet buffered? (with `block`, waits for it.)
      #: (bool) -> bool
      def packet_ready(block)
        sock = @sock
        while true
          if sock.available >= 4
            len = Wire.u24le(sock.inbuf, sock.rpos)
            return true if len >= 0xffffff || sock.available >= 4 + len
            need = 4 + len
          else
            need = 4
          end
          if block
            sock.fill_to(need)
          else
            return false unless sock.fill_nb
          end
        end
      end

      #: (Rusp::PipeEntry, bool) -> Integer
      def pump_entry(e, block)
        st = e.st
        sock = @sock
        while true
          if e.phase == 0
            # the first packet: OK, ERR, or the column count
            return 0 unless packet_ready(block)
            pk = read_packet
            h = pk.getbyte(0).to_i
            if h == 0x00
              ok_packet
              e.changes = @changes
              e.last_id = @last_id
              e.status = @status
              return 1
            elsif h == 0xff
              e.err = err_packet
              e.status = @status
              return 1
            end
            e.ncols = lenenc_at(pk, 0)
            e.phase = 1
          elsif e.phase == 1
            hs = st.remote_store
            b = sock.inbuf
            p = sock.rpos
            np = MyNative.rusp_my_cols(hs, b, p, b.bytesize, e.ncols, @deprecate_eof ? 0 : 1)
            stop = MyNative.rusp_my_stop
            if stop == 0
              sock.skip_bytes(np - p)
              if MyNative.rusp_my_same != 1 || st.column_count != e.ncols
                names = [""]
                names.clear
                i = 0
                while i < e.ncols
                  names << Wire.utf8(SQLite.rusp_rr_name(hs, i))
                  i += 1
                end
                st.remote_columns(names)
              end
              e.phase = 2
            elsif stop == 1
              if block
                sock.fill_to(MyNative.rusp_my_need)
              else
                return 0 unless sock.fill_nb
              end
            elsif stop == 3
              sock.shut
              raise ConnectionNotEstablished, "MySQL: malformed column definition"
            elsif stop == 6
              raise ConnectionNotEstablished, "MySQL: out of memory for a result"
            else
              binary_columns(st, e.ncols) # (Ruby's reader, waiting for what it needs)
              e.phase = 2
            end
          else
            hs = st.remote_store
            b = sock.inbuf
            p = sock.rpos
            np = MyNative.rusp_my_rows(hs, b, p, b.bytesize, e.ncols)
            sock.skip_bytes(np - p) if np > p
            stop = MyNative.rusp_my_stop
            if stop == 2
              k = MyNative.rusp_my_eofkind
              e.status = k > 0 ? MyNative.rusp_my_status : @status
              if k == 2
                e.changes = MyNative.rusp_my_changes
                e.last_id = MyNative.rusp_my_lastid
              end
              return 1
            elsif stop == 1
              if block
                sock.fill_to(MyNative.rusp_my_need)
              else
                return 0 unless sock.fill_nb
              end
            elsif stop == 3
              sock.shut
              raise ConnectionNotEstablished, "MySQL: malformed row"
            elsif stop == 6
              raise ConnectionNotEstablished, "MySQL: out of memory for a result"
            else
              # a packet the C parser leaves to Ruby (an ERR, a 16 MB row,
              # a FLOAT column): whole, or waited for
              return 0 unless packet_ready(block)
              b2 = read_packet
              if eof_packet?
                eof_status
                e.status = @status
                return 1
              end
              if b2.getbyte(0).to_i == 0xff
                e.err = err_packet
                return 1
              end
              binary_row(st, b2, e.ncols)
            end
          end
        end
      end

      #: (Rusp::PipeEntry, Array[untyped]) -> void
      def finish_pipelined(e, binds)
        @status = e.status
        @in_txn = (@status & SERVER_STATUS_IN_TRANS) != 0
        @changes = e.changes if e.changes >= 0
        @last_id = e.last_id if e.last_id > 0
        err = e.err
        raise err if err
        nil
      end

      # The column definitions of an execution: parsed in C (MyNative) into
      # the statement's store; the names become Strings only when they are
      # not the last execution's.
      #: (Rusp::SQLite::Statement, Integer) -> void
      def binary_columns(st, ncols)
        h = st.remote_store
        sock = @sock
        while true
          b = sock.inbuf
          p = sock.rpos
          np = MyNative.rusp_my_cols(h, b, p, b.bytesize, ncols, @deprecate_eof ? 0 : 1)
          stop = MyNative.rusp_my_stop
          if stop == 0
            sock.skip_bytes(np - p)
            @seq = (MyNative.rusp_my_seq + 1) & 255
            if MyNative.rusp_my_same != 1 || st.column_count != ncols
              names = [""]
              names.clear
              i = 0
              while i < ncols
                names << Wire.utf8(SQLite.rusp_rr_name(h, i))
                i += 1
              end
              st.remote_columns(names)
            end
            return nil
          end
          if stop == 1
            sock.fill_to(MyNative.rusp_my_need)
          elsif stop == 3
            sock.shut
            raise ConnectionNotEstablished, "MySQL: malformed column definition"
          elsif stop == 6
            raise Error, "out of memory for a database result"
          else
            # a name with a NUL, a 16 MB packet: read in Ruby
            names = [""]
            names.clear
            ct = [0]
            ct.clear
            cf = [0]
            cf.clear
            read_columns(ncols, names, ct, cf)
            st.remote_columns(names)
            i = 0
            while i < ncols
              st.remote_kind(i, ct[i], cf[i])
              i += 1
            end
            return nil
          end
        end
      end

      # Further result sets (a CALL's status): read and dropped.
      #: () -> void
      def drain_more
        while (@status & SERVER_MORE_RESULTS) != 0
          pk = read_packet
          h = pk.getbyte(0).to_i
          if h == 0x00
            ok_packet
          elsif h == 0xff
            raise err_packet
          else
            n = lenenc_at(pk, 0)
            i = 0
            while i < n
              read_packet
              i += 1
            end
            read_packet unless @deprecate_eof
            while true
              read_packet
              if eof_packet?
                eof_status
                break
              end
            end
          end
        end
        nil
      end

      # Binary rows, in C (MyNative) up to the packet that ends them; a row
      # MyNative leaves (a FLOAT column, a 16 MB packet) is read here.
      #: (Rusp::SQLite::Statement, Integer) -> void
      def read_binary_rows(st, n)
        h = st.remote_store
        sock = @sock
        while true
          b = sock.inbuf
          p = sock.rpos
          np = MyNative.rusp_my_rows(h, b, p, b.bytesize, n)
          if np > p
            sock.skip_bytes(np - p)
            @seq = (MyNative.rusp_my_seq + 1) & 255
          end
          stop = MyNative.rusp_my_stop
          if stop == 2
            # the EOF/OK after the rows, read in C (as eof_status reads it)
            k = MyNative.rusp_my_eofkind
            if k == 2
              @changes = MyNative.rusp_my_changes
              id = MyNative.rusp_my_lastid
              @last_id = id if id > 0
            end
            if k > 0
              @status = MyNative.rusp_my_status
              @in_txn = (@status & SERVER_STATUS_IN_TRANS) != 0
            end
            return nil
          elsif stop == 1
            sock.fill_to(MyNative.rusp_my_need)
          elsif stop == 3
            sock.shut
            raise ConnectionNotEstablished, "MySQL: malformed row"
          elsif stop == 6
            raise Error, "out of memory for a database result"
          else
            b = read_packet
            if eof_packet?
              eof_status
              return nil
            end
            raise err_packet if b.getbyte(0).to_i == 0xff
            binary_row(st, b, n)
          end
        end
      end

      # One binary row decoded in Ruby.
      #: (Rusp::SQLite::Statement, String, Integer) -> void
      def binary_row(st, b, n)
        h = st.remote_store
        nb = (n + 7 + 2) / 8
        p = 1 + nb
        i = 0
        while i < n
          bit = i + 2
          if (b.getbyte(1 + bit / 8).to_i & (1 << (bit % 8))) != 0
            st.remote_null_cell
            i += 1
            next
          end
          tf = SQLite.rusp_rr_kind(h, i)
          t = tf & 255
          uns = ((tf >> 8) & UNSIGNED_FLAG) != 0
          case t
          when T_LONGLONG
            v = Wire.i64le(b, p)
            st.remote_int_cell(v)
            p += 8
          when T_LONG, T_INT24
            v = Wire.u32le(b, p)
            v -= 0x100000000 if !uns && v >= 0x80000000
            st.remote_int_cell(v)
            p += 4
          when T_SHORT, T_YEAR
            v = Wire.u16le(b, p)
            v -= 0x10000 if !uns && v >= 0x8000 && t == T_SHORT
            st.remote_int_cell(v)
            p += 2
          when T_TINY
            v = b.getbyte(p).to_i
            v -= 256 if !uns && v >= 128
            st.remote_int_cell(v)
            p += 1
          when T_DOUBLE
            st.remote_float_cell(b.byteslice(p, 8).to_s.unpack1("E").to_f)
            p += 8
          when T_FLOAT
            f = b.byteslice(p, 4).to_s.unpack1("e").to_f
            st.remote_cell(f.round(7 - (f.abs >= 1.0 ? Math.log10(f.abs).floor + 1 : 0)).to_s, SQLite::FLOAT)
            p += 4
          when T_DATE, T_DATETIME, T_TIMESTAMP
            len = b.getbyte(p).to_i
            st.remote_cell(MySQL.date_text(b, p + 1, len, t == T_DATE), SQLite::TEXT)
            p += 1 + len
          when T_TIME
            len = b.getbyte(p).to_i
            st.remote_cell(MySQL.time_text(b, p + 1, len), SQLite::TEXT)
            p += 1 + len
          else
            l = lenenc_at(b, p)
            v = b.byteslice(@lp, l).to_s
            p = @lp + l
            k = MySQL.cell_type(t, SQLite.rusp_rr_aux(h, i))
            if k == SQLite::TEXT
              st.remote_cell(v, SQLite::TEXT)
            elsif k == -1
              st.remote_cell(v, v.include?(".") ? SQLite::FLOAT : SQLite::INTEGER)
            else
              st.remote_cell(v, k)
            end
          end
          i += 1
        end
        st.remote_row_done
        nil
      end

      # COM_SET_OPTION: several statements per COM_QUERY on or off.
      #: (bool) -> void
      def set_multi(on)
        command(0x1b, Wire.le(on ? 0 : 1, 2))
        pk = read_packet
        raise SQLError.new("MySQL: " + err_packet.message, 0) if pk.getbyte(0).to_i == 0xff
        nil
      end

      # COM_QUERY, results read and dropped (any number of statements).
      #: (String) -> void
      def exec(sql)
        drain_pipeline unless @pending.empty?
        if sql.include?(";")
          set_multi(true)
          begin
            exec_one(sql)
          ensure
            set_multi(false)
          end
        else
          exec_one(sql)
        end
      end

      #: (String) -> void
      def exec_one(sql)
        q = SQLText.dialect(sql, 2)
        command(0x03, q)
        err = nil
        while true
          pk = read_packet
          h = pk.getbyte(0).to_i
          if h == 0x00
            ok_packet
          elsif h == 0xff
            err = err_packet if err.nil?
            break
          else
            n = lenenc_at(pk, 0)
            i = 0
            while i < n
              read_packet
              i += 1
            end
            read_packet unless @deprecate_eof
            while true
              read_packet
              if eof_packet?
                eof_status
                break
              end
            end
          end
          break if (@status & SERVER_MORE_RESULTS) == 0
        end
        if err
          raise err unless err.code == 1061 && q.end_with?("/*rusp:ifne*/")
        end
        h = q.lstrip[0, 6].to_s.upcase
        if h.start_with?("CREATE") || h.start_with?("ALTER") || h.start_with?("DROP") || h.start_with?("RENAME")
          clear_statements
          forget_tables
        end
        nil
      end

      # ---- catalog --------------------------------------------------------

      #: (String) -> Array[Hash[String, untyped]]
      def table_xinfo(table)
        rows = execute("SELECT COLUMN_NAME AS name, COLUMN_TYPE AS sql_type, IS_NULLABLE AS nullable, COLUMN_DEFAULT AS dflt, " \
                       "COLUMN_KEY AS ckey, EXTRA AS extra, GENERATION_EXPRESSION AS gen, DATA_TYPE AS dtype " \
                       "FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? ORDER BY ORDINAL_POSITION", [table])
        out = SQLite::Database.row_list
        rows.each do |r|
          st = r["sql_type"].to_s
          extra = r["extra"].to_s
          gen = extra.include?("GENERATED") && !extra.include?("DEFAULT_GENERATED")
          h = SQLite::Database.new_row
          h["name"] = r["name"].to_s
          h["type"] = MySQL.rusp_type(st)
          h["sql_type"] = st
          h["notnull"] = r["nullable"].to_s == "NO" ? 1 : 0
          h["pk"] = r["ckey"].to_s == "PRI" ? 1 : 0
          h["hidden"] = gen ? (extra.include?("STORED") ? 3 : 2) : 0
          h["generated"] = gen ? MySQL.expr(r["gen"].to_s) : ""
          d = r["dflt"]
          h["dflt_value"] = gen ? nil : MySQL.default_literal(d.nil? ? "" : d.to_s, d.nil?, r["dtype"].to_s, extra)
          h["auto_increment"] = extra.include?("auto_increment") ? 1 : 0
          out << h
        end
        out
      end

      #: () -> Array[String]
      def table_names
        execute("SELECT TABLE_NAME AS name FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE = 'BASE TABLE' ORDER BY TABLE_NAME",
                [""].first(0)).map { |r| r["name"].to_s }
      end

      #: (String) -> Array[Array[String]]
      def index_list(table)
        out = [[""]].first(0)
        rows = execute("SELECT INDEX_NAME AS name, NON_UNIQUE AS nu, COLUMN_NAME AS col FROM information_schema.STATISTICS " \
                       "WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND INDEX_NAME <> 'PRIMARY' ORDER BY INDEX_NAME, SEQ_IN_INDEX", [table])
        cur = ""
        row = [""]
        rows.each do |r|
          n = r["name"].to_s
          if n != cur
            out << row unless cur.empty?
            cur = n
            row = [n, r["nu"].to_i == 0 ? "1" : "0", ""]
          end
          row << r["col"].to_s
        end
        out << row unless cur.empty?
        out
      end

      #: (String) -> Array[Hash[String, untyped]]
      def foreign_keys(table)
        rows = execute("SELECT k.CONSTRAINT_NAME AS name, k.COLUMN_NAME AS from_col, k.REFERENCED_TABLE_NAME AS to_table, " \
                       "k.REFERENCED_COLUMN_NAME AS to_col, r.DELETE_RULE AS del FROM information_schema.KEY_COLUMN_USAGE k " \
                       "JOIN information_schema.REFERENTIAL_CONSTRAINTS r ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME " \
                       "WHERE k.TABLE_SCHEMA = DATABASE() AND k.TABLE_NAME = ? AND k.REFERENCED_TABLE_NAME IS NOT NULL ORDER BY k.CONSTRAINT_NAME", [table])
        out = SQLite::Database.row_list
        rows.each do |r|
          h = SQLite::Database.new_row
          h["name"] = r["name"].to_s
          h["from"] = r["from_col"].to_s
          h["table"] = r["to_table"].to_s
          h["to"] = r["to_col"].to_s
          h["on_delete"] = r["del"].to_s
          out << h
        end
        out
      end

      #: (String) -> Array[Array[String]]
      def check_constraints(table)
        out = [[""]].first(0)
        execute("SELECT c.CONSTRAINT_NAME AS name, c.CHECK_CLAUSE AS expr FROM information_schema.CHECK_CONSTRAINTS c " \
                "JOIN information_schema.TABLE_CONSTRAINTS t ON t.CONSTRAINT_SCHEMA = c.CONSTRAINT_SCHEMA AND t.CONSTRAINT_NAME = c.CONSTRAINT_NAME " \
                "WHERE t.TABLE_SCHEMA = DATABASE() AND t.TABLE_NAME = ? ORDER BY c.CONSTRAINT_NAME", [table]).each do |r|
          out << [r["name"].to_s, MySQL.expr(r["expr"].to_s)]
        end
        out
      end

      #: (String) -> bool
      def lookup_serial(table)
        true
      end
    end

    # The SQL with its ?-placeholders replaced by quoted literals (for the
    # statements MySQL cannot prepare).
    #: (String, Array[untyped]) -> String
    def self.interpolate(sql, binds)
      out = +""
      bi = 0
      i = 0
      n = sql.bytesize
      start = 0
      while i < n
        c = sql.getbyte(i).to_i
        if c == 39 || c == 34 || c == 96
          j = sql.index(c.chr, i + 1)
          i = j.nil? ? n : j + 1
        elsif c == 63 && bi < binds.size
          out << sql.byteslice(start, i - start).to_s << MySQL.literal(binds[bi])
          bi += 1
          i += 1
          start = i
        else
          i += 1
        end
      end
      out << sql.byteslice(start, n - start).to_s
      out
    end

    def self.literal(v)
      return "NULL" if v.nil?
      return "1" if v == true
      return "0" if v == false
      return v.to_s if v.is_a?(Integer) || v.is_a?(Float)
      s = v.to_s
      return "X'" + s.unpack1("H*").to_s + "'" if s.encoding == Encoding::BINARY && !s.ascii_only?
      "'" + s.gsub("'", "''") + "'"
    end

    # A stored expression (CHECK, generated column) as written:
    # (`price` * `quantity`) -> price * quantity.
    #: (String) -> String
    def self.expr(e)
      x = e.gsub(/`([A-Za-z_][A-Za-z0-9_]*)`/) { |m| m[1, m.size - 2].to_s }
      x = x.gsub("`", "\"")
      SQLText.unwrap(SQLText.unwrap(x))
    end

    # information_schema's COLUMN_DEFAULT as a SQL literal.
    def self.default_literal(d, none, dtype, extra)
      return nil if none
      if extra.include?("DEFAULT_GENERATED")
        e = d.sub(/\A_utf8mb4\\?'/, "'").sub(/\\'\z/, "'")
        return e.start_with?("'") ? e : e
      end
      return d if d.match?(/\A-?\d+(\.\d+)?\z/) && !["char", "varchar", "text", "tinytext", "mediumtext", "longtext", "enum", "set", "date", "datetime", "time", "timestamp", "json"].include?(dtype)
      return d if d == "CURRENT_TIMESTAMP" || d.start_with?("CURRENT_TIMESTAMP(")
      "'" + d.gsub("'", "''") + "'"
    end
  end

  module DB
    #: (Rusp::DBConfig) -> Rusp::RemoteDB
    def self.open_mysql(cfg)
      MySQL::Connection.new(cfg)
    end
  end
end

