# Rusp::PG -- a PostgreSQL client in Ruby: the frontend/backend protocol
# v3 over Rusp's own sockets (lib/rusp/net/socket.rb), no libpq.
#
# * startup with SCRAM-SHA-256, md5 or cleartext password authentication
#   (SHA-256/HMAC from Rusp::Crypto, PBKDF2 from Rusp::BCrypt, MD5 from
#   Digest: no OpenSSL);
# * the extended query protocol: each distinct SQL text is parsed once per
#   connection into a named server-side statement (Parse + Describe), then
#   every execution is one Bind + Execute + Sync round trip;
# * results in text format, decoded by column type OID into the cells of a
#   Rusp::SQLite::Statement in remote mode (integers, floats, numerics,
#   booleans as 1/0, bytea as binary, everything else as UTF-8 text);
# * ErrorResponse fields mapped to Rusp's error classes by
#   SQLSTATE; NOTICE/WARNING kept (Rusp::DB.notices) and, with
#   RUSP_DB_NOTICES=1, printed.
#
# Not done: TLS (sslmode other than disable/prefer/allow is refused),
# COPY, LISTEN/NOTIFY, cancel requests.
# (its core libraries come first: the `needs` lines of integration.rusp)

module Rusp
  # The hot part of reading a result: the messages after Bind/Execute
  # (BindComplete, DataRow ..., CommandComplete, ReadyForQuery) parsed in
  # C straight out of the socket's input buffer into the statement's
  # result store (rusp_rr_* in lib/rusp/record/adapters/sqlite.rb): no
  # String per message or per cell. Anything else (an ErrorResponse, a
  # notice, a parameter status) stops the parser and is read in Ruby.
  module PGNative
    ffi_source <<~'C'
      #include <stdint.h>
      #include <string.h>
      extern char *rusp_rr_bytes(intptr_t h, intptr_t len, int t);
      extern intptr_t rusp_rr_add_int(intptr_t h, intptr_t v);
      extern intptr_t rusp_rr_add_null(intptr_t h);
      extern intptr_t rusp_rr_row_done(intptr_t h);
      extern const int64_t *rusp_rr_kinds(intptr_t h, intptr_t *n);
      /* Why rusp_pg_rows stopped: 1 needs more input (rusp_pg_need bytes
         from the read position), 2 ReadyForQuery read, 3 a malformed
         message, 4 a message for Ruby (not consumed), 6 out of memory. */
      static intptr_t rusp_pg_stop_v, rusp_pg_need_v, rusp_pg_z_v, rusp_pg_changes_v = -1;
      static uint32_t rusp_pg_u32(const unsigned char *p) {
        return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
      }
      /* An optional "-" and 1..18 digits (as Wire.dec_at). */
      static int rusp_pg_dec(const unsigned char *s, intptr_t n, intptr_t *out) {
        if (n <= 0 || n > 18) return 0;
        intptr_t k = s[0] == '-' ? 1 : 0;
        if (k >= n) return 0;
        intptr_t v = 0;
        for (; k < n; k++) {
          if (s[k] < '0' || s[k] > '9') return 0;
          v = v * 10 + (s[k] - '0');
        }
        *out = s[0] == '-' ? -v : v;
        return 1;
      }
      static int rusp_pg_text(intptr_t h, const unsigned char *v, intptr_t l, int t) {
        char *w = rusp_rr_bytes(h, l, t);
        if (!w) return 0;
        if (l > 0) memcpy(w, v, (size_t)l);
        return 1;
      }
      static int rusp_pg_hexval(int c) {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        return 0;
      }
      /* bytea: hex format (\x...) or the escape format (\\ and \ooo). */
      static int rusp_pg_bytea(intptr_t h, const unsigned char *v, intptr_t l) {
        if (l >= 2 && v[0] == 92 && v[1] == 'x') {
          intptr_t n = (l - 2) / 2;
          char *w = rusp_rr_bytes(h, n, 4);
          if (!w) return 0;
          for (intptr_t i = 0; i < n; i++) w[i] = (char)((rusp_pg_hexval(v[2 + 2 * i]) << 4) | rusp_pg_hexval(v[3 + 2 * i]));
          return 1;
        }
        intptr_t n = 0;
        for (intptr_t i = 0; i < l; n++) {
          if (v[i] == 92 && i + 1 < l) i += v[i + 1] == 92 ? 2 : 4;
          else i += 1;
        }
        char *w = rusp_rr_bytes(h, n, 4);
        if (!w) return 0;
        intptr_t o = 0;
        for (intptr_t i = 0; i < l && o < n;) {
          if (v[i] == 92 && i + 1 < l) {
            if (v[i + 1] == 92) { w[o++] = 92; i += 2; continue; }
            int x = 0;
            for (intptr_t k = i + 1; k < i + 4 && k < l && v[k] >= '0' && v[k] <= '7'; k++) x = x * 8 + (v[k] - '0');
            w[o++] = (char)(x & 255);
            i += 4;
          } else {
            w[o++] = (char)v[i++];
          }
        }
        return 1;
      }
      /* One cell by its column's kind (PG::K_*). */
      static int rusp_pg_cell(intptr_t h, intptr_t k, const unsigned char *v, intptr_t l) {
        intptr_t iv = 0;
        switch (k) {
          case 1: /* K_INT */
            if (rusp_pg_dec(v, l, &iv)) return rusp_rr_add_int(h, iv) == 0;
            return rusp_pg_text(h, v, l, 1);
          case 2: return rusp_pg_text(h, v, l, 2); /* K_FLOAT */
          case 3: return rusp_rr_add_int(h, l == 1 && v[0] == 't' ? 1 : 0) == 0; /* K_BOOL */
          case 4: /* K_NUMERIC: an integer, or a FLOAT's text */
            for (intptr_t i = 0; i < l; i++)
              if (v[i] == '.' || v[i] == 'e' || v[i] == 'N' || v[i] == 'I') return rusp_pg_text(h, v, l, 2);
            if (rusp_pg_dec(v, l, &iv)) return rusp_rr_add_int(h, iv) == 0;
            return rusp_pg_text(h, v, l, 1);
          case 5: return rusp_pg_bytea(h, v, l); /* K_BYTEA */
          default: return rusp_pg_text(h, v, l, 3);
        }
      }
      /* 1 a row added, 0 malformed, -1 out of memory. */
      static int rusp_pg_datarow(intptr_t h, const unsigned char *m, intptr_t ml) {
        if (ml < 2) return 0;
        intptr_t n = ((intptr_t)m[0] << 8) | m[1];
        intptr_t p = 2, nk = 0;
        const int64_t *kinds = rusp_rr_kinds(h, &nk);
        for (intptr_t i = 0; i < n; i++) {
          if (p + 4 > ml) return 0;
          intptr_t l = (intptr_t)(int32_t)rusp_pg_u32(m + p);
          p += 4;
          if (l < 0) {
            if (rusp_rr_add_null(h) != 0) return -1;
            continue;
          }
          if (p + l > ml) return 0;
          if (!rusp_pg_cell(h, i < nk ? (intptr_t)kinds[i] : 0, m + p, l)) return -1;
          p += l;
        }
        rusp_rr_row_done(h);
        return 1;
      }
      /* CommandComplete: the row count of INSERT/UPDATE/DELETE/MERGE/COPY. */
      static void rusp_pg_tag(const unsigned char *m, intptr_t ml) {
        intptr_t e = 0;
        while (e < ml && m[e]) e++;
        intptr_t sp = -1;
        for (intptr_t i = 0; i < e; i++) if (m[i] == ' ') sp = i;
        if (sp < 0) return;
        if (!((e >= 6 && (memcmp(m, "INSERT", 6) == 0 || memcmp(m, "UPDATE", 6) == 0 || memcmp(m, "DELETE", 6) == 0 ||
                          memcmp(m, "MERGE ", 6) == 0)) || (e >= 4 && memcmp(m, "COPY", 4) == 0))) return;
        intptr_t v = 0;
        /* (at most 18 digits: a longer count from a hostile server overflowed) */
        for (intptr_t i = sp + 1; i < e && i <= sp + 18 && m[i] >= '0' && m[i] <= '9'; i++) v = v * 10 + (m[i] - '0');
        rusp_pg_changes_v = v;
      }
      /* Parses the messages in buf[pos, end) into store h; answers the
         position after the last one consumed (rusp_pg_stop says why). */
      intptr_t rusp_pg_rows(intptr_t h, const char *buf, intptr_t pos, intptr_t end) {
        const unsigned char *b = (const unsigned char *)buf;
        for (;;) {
          if (end - pos < 5) { rusp_pg_need_v = 5; rusp_pg_stop_v = 1; return pos; }
          unsigned char t = b[pos];
          uint32_t len = rusp_pg_u32(b + pos + 1);
          if (len < 4 || len > 0x40000000u) { rusp_pg_stop_v = 3; return pos; }
          if (end - pos < (intptr_t)len + 1) { rusp_pg_need_v = (intptr_t)len + 1; rusp_pg_stop_v = 1; return pos; }
          const unsigned char *m = b + pos + 5;
          intptr_t ml = (intptr_t)len - 4;
          switch (t) {
            case 'D': {
              int r = rusp_pg_datarow(h, m, ml);
              if (r <= 0) { rusp_pg_stop_v = r == 0 ? 3 : 6; return pos; }
              break;
            }
            case 'C': rusp_pg_tag(m, ml); break;
            case '1': case '2': case '3': case 'n': case 's': break;
            case 'Z':
              rusp_pg_z_v = ml > 0 ? m[0] : 'I';
              rusp_pg_stop_v = 2;
              return pos + (intptr_t)len + 1;
            default:
              rusp_pg_stop_v = 4;
              return pos;
          }
          pos += (intptr_t)len + 1;
        }
      }
      intptr_t rusp_pg_stop(void) { return rusp_pg_stop_v; }
      intptr_t rusp_pg_need(void) { return rusp_pg_need_v; }
      intptr_t rusp_pg_z(void) { return rusp_pg_z_v; }
      /* The last CommandComplete's row count (-1: none since the last call). */
      intptr_t rusp_pg_changes_take(void) { intptr_t v = rusp_pg_changes_v; rusp_pg_changes_v = -1; return v; }
    C

    ffi_func :rusp_pg_rows, [:long, :str, :long, :long], :long
    ffi_func :rusp_pg_stop, [], :long
    ffi_func :rusp_pg_need, [], :long
    ffi_func :rusp_pg_z, [], :long
    ffi_func :rusp_pg_changes_take, [], :long
  end

  module PG
    # Type OIDs decoded specially.
    BOOL = 16
    BYTEA = 17
    INT8 = 20
    INT2 = 21
    INT4 = 23
    OID = 26
    XID = 28
    FLOAT4 = 700
    FLOAT8 = 701
    NUMERIC = 1700

    # How a column's text is turned into a cell (per column, from its OID).
    K_TEXT = 0
    K_INT = 1
    K_FLOAT = 2
    K_BOOL = 3
    K_NUMERIC = 4
    K_BYTEA = 5

    #: (Integer) -> Integer
    def self.kind_of(oid)
      case oid
      when INT8, INT2, INT4, OID, XID then K_INT
      when FLOAT4, FLOAT8 then K_FLOAT
      when BOOL then K_BOOL
      when NUMERIC then K_NUMERIC
      when BYTEA then K_BYTEA
      else K_TEXT
      end
    end

    # The Rusp exception for an ErrorResponse.
    #: (String, String, String) -> ActiveRecord::StatementInvalid
    def self.error_for(state, msg, detail)
      full = detail.empty? ? msg : msg + "\nDETAIL:  " + detail
      e = case state
          when "23505" then RecordNotUnique.new(full, 2067)
          when "23502" then NotNullViolation.new(full, 1299)
          when "23503" then InvalidForeignKey.new(full, 787)
          when "23514" then CheckViolation.new(full, 275)
          when "40P01" then Deadlocked.new(full, 5)
          when "40001" then SerializationFailure.new(full, 5)
          when "55P03" then LockWaitTimeout.new(full, 5)
          when "57014" then QueryCanceled.new(full, 9)
          when "22001" then ValueTooLong.new(full, 18)
          when "22003" then ValueOutOfRange.new(full, 20)
          else
            if state.start_with?("23")
              ConstraintError.new(full, 19)
            else
              SQLError.new(full, 1)
            end
          end
      e.sql_state = state
      e
    end

    #: (String) -> String
    def self.bytea_decode(s)
      if s.start_with?("\\x")
        [s.byteslice(2, s.bytesize - 2).to_s].pack("H*").b
      else
        # escape format (bytea_output = escape): \\ and \ooo
        out = "".b
        i = 0
        n = s.bytesize
        while i < n
          c = s.getbyte(i).to_i
          if c == 92 && i + 1 < n
            if s.getbyte(i + 1).to_i == 92
              out << 92.chr
              i += 2
            else
              out << s.byteslice(i + 1, 3).to_s.to_i(8).chr
              i += 4
            end
          else
            out << c.chr
            i += 1
          end
        end
        out
      end
    end

    # The end of every Bind (no result format codes: all text), then
    # Execute (unnamed portal, all rows) and Sync.
    EXEC_SYNC = (Wire.be16(0) + "E".b + Wire.be32(9) + 0.chr + Wire.be32(0) + "S".b + Wire.be32(4)).freeze

    class Connection < RemoteBase
      # @rbs @sock: Rusp::DBSocket
      # @rbs @params: Hash[String, String]

      #: (Rusp::DBConfig) -> void
      def initialize(cfg)
        super(cfg)
        @params = DBConfig.str_table
        @status = 73 # 'I'
        @backend_pid = 0
        @tag = ""
        @sock = DBSocket.new(-1, 1000)
        @wbuf = "".b
        # parked requests' queries in flight at once (RemoteBase#run_pipelined)
        @pipe_max = (ENV["RUSP_PG_PIPELINE"] || "32").to_i
        connect_now
      end

      #: () -> Integer
      def kind
        1
      end

      def adapter_name
        "PostgreSQL"
      end

      def parameter_status(name)
        @params[name]
      end

      def backend_pid
        @backend_pid
      end

      # ---- connection ---------------------------------------------------

      #: () -> void
      def connect_now
        c = @config
        port = c.port > 0 ? c.port : 5432
        unix = ""
        host = c.host
        if !c.socket.empty?
          unix = c.socket.end_with?(".s.PGSQL.#{port}") ? c.socket : c.socket.chomp("/") + "/.s.PGSQL.#{port}"
        elsif host.start_with?("/")
          unix = host.chomp("/") + "/.s.PGSQL.#{port}"
        elsif host.empty?
          host = "localhost"
        end
        mode = c.sslmode.downcase
        @sock = DBSocket.open_to(host, port, unix, c.connect_timeout * 1000)
        @unix_sock = !unix.empty?
        # sslmode prefer, require, verify-ca, verify-full: TLS before the
        # startup message (rusp/db_tls; never over a Unix socket)
        if unix.empty? && !mode.empty? && mode != "disable" && mode != "allow"
          @sock = Rusp.db_tls_start(@sock, host, mode, c.variables["sslrootcert"].to_s, c.connect_timeout * 1000)
          @pipe_max = 0 if @sock.tls? # (see rusp/db_tls: no pipelining over TLS)
        end
        user = c.username.empty? ? (ENV["USER"] || "postgres") : c.username
        db = c.database.empty? ? user : c.database
        body = "".b
        body << Wire.be32(196608)
        PG.kv(body, "user", user)
        PG.kv(body, "database", db)
        PG.kv(body, "client_encoding", "UTF8")
        PG.kv(body, "DateStyle", "ISO")
        PG.kv(body, "application_name", ENV["RUSP_APP_NAME"] || "rusp")
        # Quoting doubles ' and leaves \ alone: that is only right with
        # standard_conforming_strings on (the default since 9.1, but a
        # server or role setting can turn it off).
        PG.kv(body, "standard_conforming_strings", "on")
        @allow_cleartext = c.variables["allow_cleartext_password"] == "true"
        c.variables.each do |k, v|
          next if k == "pool" || k == "timeout" || k == "reconnect" || k == "prepared_statements" || k == "schema_search_path"
          next if k == "sslrootcert" || k == "sslcert" || k == "sslkey" # (client-side TLS settings, not server parameters)
          next if k == "standard_conforming_strings" || k == "allow_cleartext_password"
          PG.kv(body, k, v)
        end
        body << 0.chr
        @sock.send_bytes(Wire.be32(body.bytesize + 4) + body)
        authenticate(user, c.password)
        # ParameterStatus, BackendKeyData ... ReadyForQuery (an error here
        # is FATAL: the server closes the connection after it)
        while true
          t = read_message
          case t
          when 90 # Z
            @status = @msg.getbyte(0).to_i
            break
          when 75 # K
            @backend_pid = Wire.u32be(@msg, 0)
          when 69 # E
            e = startup_error
            @sock.shut
            raise e
          end
        end
        sp = c.variables["schema_search_path"]
        exec("SET search_path TO " + sp) if sp && !sp.empty?
        @sock.timeout_ms = c.read_timeout * 1000
        @server_version = @params["server_version"] || ""
        nil
      end

      #: (String, String) -> void
      def authenticate(user, password)
        while true
          t = read_message
          if t == 69 # E
            raise startup_error
          end
          raise ConnectionNotEstablished, "PostgreSQL: unexpected message #{t.chr} during authentication" unless t == 82 # R
          code = Wire.u32be(@msg, 0)
          case code
          when 0
            return nil
          when 3 # cleartext
            # Over TCP without TLS the password would cross the network in
            # clear (and a man in the middle can ask for it): only on a Unix
            # socket, or with allow_cleartext_password: true.
            unless @unix_sock || @allow_cleartext
              raise ConnectionNotEstablished, "PostgreSQL: refusing to send a cleartext password over TCP (allow_cleartext_password: true allows it)"
            end
            send_password(password)
          when 5 # md5
            salt = @msg.byteslice(4, 4).to_s
            inner = Digest::MD5.hexdigest(password + user)
            send_password("md5" + Digest::MD5.hexdigest(inner.b + salt))
          when 10 # SASL
            mechs = @msg.byteslice(4, @msg.bytesize - 4).to_s
            raise ConnectionNotEstablished, "PostgreSQL: no supported SASL mechanism (#{mechs.tr("\0", " ").strip})" unless mechs.include?("SCRAM-SHA-256\0")
            scram(password)
          else
            raise ConnectionNotEstablished, "PostgreSQL: unsupported authentication method #{code}"
          end
        end
      end

      #: (String) -> void
      def send_password(pw)
        body = pw.b + 0.chr
        @sock.send_bytes("p".b + Wire.be32(body.bytesize + 4) + body)
        nil
      end

      # RFC 5802/7677 SCRAM-SHA-256 (without channel binding).
      #: (String) -> void
      def scram(password)
        nonce = Base64.strict_encode64(SecureRandom.random_bytes(18))
        first_bare = "n=,r=" + nonce
        first = "n,," + first_bare
        mech = "SCRAM-SHA-256".b + 0.chr
        body = mech + Wire.be32(first.bytesize) + first.b
        @sock.send_bytes("p".b + Wire.be32(body.bytesize + 4) + body)
        t = read_message
        raise startup_error if t == 69
        raise ConnectionNotEstablished, "PostgreSQL: bad SCRAM exchange" unless t == 82 && Wire.u32be(@msg, 0) == 11
        server_first = @msg.byteslice(4, @msg.bytesize - 4).to_s.dup # (a fresh String: force_encoding below)
        r = ""
        salt = ""
        iters = 0
        server_first.split(",").each do |part|
          if part.start_with?("r=") then r = part[2..].to_s
          elsif part.start_with?("s=") then salt = Base64.decode64(part[2..].to_s)
          elsif part.start_with?("i=") then iters = part[2..].to_s.to_i
          end
        end
        raise ConnectionNotEstablished, "PostgreSQL: bad SCRAM server nonce" unless r.start_with?(nonce) && iters > 0
        # (the server picks the iteration count: a hostile one would make
        # PBKDF2 run for hours)
        raise ConnectionNotEstablished, "PostgreSQL: SCRAM iteration count #{iters} is too high" if iters > 1_000_000
        salted = PG.pbkdf2(password, salt, iters)
        client_key = Crypto.hmac_sha256(salted, "Client Key")
        stored_key = Digest::SHA256.digest(client_key)
        without_proof = "c=biws,r=" + r
        auth_message = first_bare + "," + server_first.force_encoding(Encoding::UTF_8) + "," + without_proof
        sig = Crypto.hmac_sha256(stored_key, auth_message)
        proof = Wire.xor(client_key, sig)
        final = without_proof + ",p=" + Base64.strict_encode64(proof)
        @sock.send_bytes("p".b + Wire.be32(final.bytesize + 4) + final.b)
        t = read_message
        raise startup_error if t == 69
        raise ConnectionNotEstablished, "PostgreSQL: bad SCRAM final message" unless t == 82 && Wire.u32be(@msg, 0) == 12
        server_final = @msg.byteslice(4, @msg.bytesize - 4).to_s
        server_key = Crypto.hmac_sha256(salted, "Server Key")
        want = "v=" + Base64.strict_encode64(Crypto.hmac_sha256(server_key, auth_message))
        unless Rusp.secure_compare(server_final.b, want.b)
          raise ConnectionNotEstablished, "PostgreSQL: the server's SCRAM signature does not match"
        end
        nil
      end

      #: () -> Rusp::Error
      def startup_error
        f = PG.fields(@msg)
        state = f["C"] || ""
        msg = "PostgreSQL: " + (f["M"] || "connection failed")
        return NoDatabaseError.new(msg) if state == "3D000"
        ConnectionNotEstablished.new(msg)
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
            @sock.send_bytes("X".b + Wire.be32(4))
          rescue ConnectionNotEstablished
            nil
          end
        end
        @sock.shut
        nil
      end

      # ---- messages -----------------------------------------------------

      # Reads one backend message: answers its type byte; the body is in @msg
      # (asynchronous ones -- notices, parameter status, notifications --
      # are handled here and skipped).
      #: () -> Integer
      def read_message
        while true
          t = take_message
          return t unless async_message(t)
        end
      end

      # Exactly one message: answers its type byte; the body is in @msg.
      #: () -> Integer
      def take_message
        @sock.fill_to(5)
        b = @sock.inbuf
        p = @sock.rpos
        t = b.getbyte(p).to_i
        len = Wire.u32be(b, p + 1)
        if len < 4 || len > 0x40000000
          @sock.shut
          raise ConnectionNotEstablished, "PostgreSQL: malformed message (length #{len})"
        end
        @sock.skip_bytes(5)
        @msg = len > 4 ? @sock.take_bytes(len - 4) : "".b
        t
      end

      # A message that may come at any time (a notice, a parameter status,
      # a notification), handled: true. Anything else: false.
      #: (Integer) -> bool
      def async_message(t)
        case t
        when 78 # N notice
          f = PG.fields(@msg)
          add_notice((f["S"] || "NOTICE") + ": " + (f["M"] || ""))
          true
        when 83 # S parameter status
          k = Wire.cstr(@msg, 0)
          v = Wire.cstr(@msg, k.bytesize + 1)
          @params[Wire.utf8(k)] = Wire.utf8(v)
          true
        when 65 # A notification
          true
        else
          false
        end
      end

      # Reads until ReadyForQuery; answers the first error seen (or nil).
      #: () -> ActiveRecord::StatementInvalid?
      def drain
        err = nil
        while true
          t = read_message
          if t == 90
            @status = @msg.getbyte(0).to_i
            @in_txn = @status != 73
            return err
          end
          err = error_from_msg if t == 69 && err.nil?
        end
      end

      #: () -> ActiveRecord::StatementInvalid
      def error_from_msg
        f = PG.fields(@msg)
        PG.error_for(f["C"] || "XX000", f["M"] || "error", f["D"] || "")
      end

      # ---- statements -----------------------------------------------------

      #: (String) -> String
      def translate(sql)
        s = SQLText.dialect(sql, 1)
        if s.match?(/\AINSERT\s+INTO\s/i) && !s.match?(/\sRETURNING\s/i)
          m = s.match(/\AINSERT\s+INTO\s+"?([\w.]+)"?/i)
          if m && serial_table?(m[1].to_s)
            s = s + " RETURNING \"id\" /*rusp:id*/"
          end
        end
        SQLText.dollar_params(s)
      end

      #: (String) -> bool
      def lookup_serial(table)
        rows = execute("SELECT 1 AS x FROM pg_attribute a WHERE a.attrelid = to_regclass(?) AND a.attname = 'id' AND NOT a.attisdropped " \
                       "AND (a.attidentity <> '' OR EXISTS (SELECT 1 FROM pg_attrdef d WHERE d.adrelid = a.attrelid AND d.adnum = a.attnum " \
                       "AND pg_get_expr(d.adbin, d.adrelid) LIKE 'nextval%'))", [DB.quote_name(table)])
        !rows.empty?
      end

      #: (Rusp::SQLite::Statement) -> void
      def forget_statement(st)
        return nil unless st.rready && !st.rname.empty? && @sock.open?
        drain_pipeline unless @pending.empty?
        body = "S".b + st.rname.b + 0.chr
        msg = "C".b + Wire.be32(body.bytesize + 4) + body + "S".b + Wire.be32(4)
        st.rready = false
        @sock.send_bytes(msg)
        err = drain
        nil
      end

      #: () -> void
      def clear_statements
        super
        exec("DEALLOCATE ALL") if @sock.open?
        nil
      end

      # Parse + Describe, once per statement and connection.
      #: (Rusp::SQLite::Statement) -> void
      def describe(st)
        @counter += 1
        name = "f" + @counter.to_s
        q = st.rtranslated
        body = "".b
        body << name.b << 0.chr << q.b << 0.chr << Wire.be16(0)
        msg = "P".b + Wire.be32(body.bytesize + 4) + body
        d = "S".b + name.b + 0.chr
        msg << "D".b << Wire.be32(d.bytesize + 4) << d
        msg << "S".b << Wire.be32(4)
        @sock.send_bytes(msg)
        err = nil
        params = st.rparams
        params.clear
        ctypes = st.rctypes
        ctypes.clear
        kinds = st.rcflags
        kinds.clear
        names = [""]
        names.clear
        while true
          t = read_message
          case t
          when 90
            @status = @msg.getbyte(0).to_i
            @in_txn = @status != 73
            break
          when 69
            err = error_from_msg if err.nil?
          when 116 # t ParameterDescription
            n = Wire.u16be(@msg, 0)
            i = 0
            while i < n
              params << Wire.u32be(@msg, 2 + 4 * i)
              i += 1
            end
          when 84 # T RowDescription
            n = Wire.u16be(@msg, 0)
            p = 2
            i = 0
            while i < n
              nm = Wire.cstr(@msg, p)
              p += nm.bytesize + 1
              oid = Wire.u32be(@msg, p + 6)
              p += 18
              names << Wire.utf8(nm)
              ctypes << oid
              kinds << PG.kind_of(oid)
              i += 1
            end
          end
        end
        raise err if err
        st.rname = name
        st.rhead = "".b
        st.rnparams = params.size
        st.remote_columns(names)
        i = 0
        while i < kinds.size
          st.remote_kind(i, kinds[i], 0)
          i += 1
        end
        st.rid = q.end_with?("/*rusp:id*/") ? 1 : 0
        st.rready = true
        nil
      end

      #: (Rusp::SQLite::Statement, Array[untyped]) -> void
      def run_direct(st, binds)
        run_once(st, binds, true)
      end

      #: (Rusp::SQLite::Statement, Array[untyped], bool) -> void
      def run_once(st, binds, retry_stale)
        describe(st) unless st.rready
        send_bind(st, binds)
        st.remote_begin
        err = read_rows(st)
        if err
          # A statement prepared before the schema changed: parse it again
          # (outside a transaction, where nothing is lost by retrying).
          if retry_stale && (err.sql_state == "0A000" || err.sql_state == "26000") && !@in_txn
            st.rready = false
            return run_once(st, binds, false)
          end
          raise err
        end
        after_rows(st)
      end

      # Bind (unnamed portal, the statement, text parameters, text
      # results), Execute, Sync: one write.
      #: (Rusp::SQLite::Statement, Array[untyped]) -> void
      def send_bind(st, binds)
        n = st.rnparams
        if binds.size != n
          raise SQLError.new("PostgreSQL: the statement takes #{n} bind values, #{binds.size} given: #{st.sql[0, 200]}", 25)
        end
        head = st.rhead
        if head.empty?
          head = "".b
          head << 0.chr << st.rname.b << 0.chr << Wire.be16(0) << Wire.be16(n)
          st.rhead = head
        end
        body = @wbuf
        body.clear
        body << head
        types = st.rparams
        i = 0
        while i < n
          v = PG.encode(binds[i], types[i])
          if v.nil?
            body << Wire.be32(-1)
          else
            body << Wire.be32(v.bytesize) << v.b
          end
          i += 1
        end
        msg = "B".b
        msg << Wire.be32(body.bytesize + 6) << body << EXEC_SYNC
        @sock.send_bytes(msg)
        nil
      end

      # After a statement's rows: RETURNING id read, and the statement
      # cache forgotten after DDL.
      #: (Rusp::SQLite::Statement) -> void
      def after_rows(st)
        if st.rid == 1
          @last_id = st.int(0) if st.remote_step
          st.remote_done
        end
        return nil if PG.plain_dml?(st) # (no DDL: nothing to forget)
        q = st.rtranslated
        h = q[0, 6].to_s.upcase
        if h.start_with?("CREATE") || h.start_with?("ALTER") || h.start_with?("DROP") || h.start_with?("TRUNCA")
          clear_statements
          forget_tables
        end
        nil
      end

      # ---- the pipeline (RemoteBase#run_pipelined) --------------------------
      #
      # PostgreSQL's extended protocol allows any number of
      # Bind/Execute/Sync in flight: the server answers each Sync with its
      # own ReadyForQuery, in order, and an error skips only to its own
      # Sync. So the queries of several parked requests share the socket.

      #: (Rusp::SQLite::Statement, Array[untyped]) -> bool
      def pipe_ok?(st, binds)
        PG.plain_dml?(st)
      end

      #: (Rusp::SQLite::Statement) -> void
      def prepare_remote(st)
        describe(st) if PG.plain_dml?(st)
      end

      #: (Rusp::SQLite::Statement, Array[untyped]) -> void
      def send_pipelined(st, binds)
        send_bind(st, binds)
      end

      #: () -> Integer
      def socket_fd
        @sock.fd
      end

      #: (Rusp::PipeEntry, bool) -> Integer
      def pump_entry(e, block)
        sock = @sock
        h = e.st.remote_store
        while true
          b = sock.inbuf
          p = sock.rpos
          np = PGNative.rusp_pg_rows(h, b, p, b.bytesize)
          sock.skip_bytes(np - p) if np > p
          stop = PGNative.rusp_pg_stop
          if stop == 2 # ReadyForQuery: this query's answer is complete
            e.status = PGNative.rusp_pg_z
            e.changes = PGNative.rusp_pg_changes_take
            return 1
          elsif stop == 1
            if block
              sock.fill_to(PGNative.rusp_pg_need)
            else
              return 0 unless sock.fill_nb
            end
          elsif stop == 3
            sock.shut
            raise ConnectionNotEstablished, "PostgreSQL: malformed message in a result"
          elsif stop == 6
            raise ConnectionNotEstablished, "PostgreSQL: out of memory for a result"
          else
            t = take_message # (complete: the parser checked its length)
            if t == 69
              e.err = error_from_msg if e.err.nil?
            else
              async_message(t)
            end
          end
        end
      end

      #: (Rusp::PipeEntry, Array[untyped]) -> void
      def finish_pipelined(e, binds)
        @status = e.status
        @in_txn = @status != 73
        @changes = e.changes if e.changes >= 0
        st = e.st
        err = e.err
        if err
          if (err.sql_state == "0A000" || err.sql_state == "26000") && !@in_txn
            st.rready = false
            drain_pipeline unless @pending.empty?
            run_once(st, binds, false)
            return nil
          end
          raise err
        end
        after_rows(st)
      end

      # BindComplete, DataRows, CommandComplete ... ReadyForQuery, the rows
      # decoded into `st`'s result store by PGNative (in C, in place in the
      # input buffer); the other messages read here. Answers the error, if
      # the server sent one.
      #: (Rusp::SQLite::Statement) -> ActiveRecord::StatementInvalid?
      def read_rows(st)
        err = nil
        sock = @sock
        h = st.remote_store
        PGNative.rusp_pg_changes_take
        while true
          b = sock.inbuf
          p = sock.rpos
          np = PGNative.rusp_pg_rows(h, b, p, b.bytesize)
          sock.skip_bytes(np - p) if np > p
          case PGNative.rusp_pg_stop
          when 2 # ReadyForQuery
            @status = PGNative.rusp_pg_z
            @in_txn = @status != 73
            c = PGNative.rusp_pg_changes_take
            @changes = c if c >= 0
            return err
          when 1
            sock.fill_to(PGNative.rusp_pg_need)
          when 3
            # (lengths come from the server: a field must lie inside its
            # message -- a hostile or broken server must not make the
            # parser read past it)
            sock.shut
            raise ConnectionNotEstablished, "PostgreSQL: malformed message in a result"
          when 6
            raise Error, "out of memory for a database result"
          else
            t = take_message
            if t == 69
              err = error_from_msg if err.nil?
            else
              async_message(t)
            end
          end
        end
      end

      # Simple query protocol: any number of statements, rows ignored.
      #: (String) -> void
      def exec(sql)
        drain_pipeline unless @pending.empty?
        q = SQLText.dialect(sql, 1)
        body = q.b + 0.chr
        @sock.send_bytes("Q".b + Wire.be32(body.bytesize + 4) + body)
        err = drain
        raise err if err
        h = q[0, 6].to_s.upcase
        if h.start_with?("CREATE") || h.start_with?("ALTER") || h.start_with?("DROP") || h.start_with?("TRUNCA")
          @stmts.each_value do |s|
            s.rready = false
            s.remote_free unless s.busy
          end
          @stmts = RemoteBase.stmt_table
          forget_tables
          body = "DEALLOCATE ALL".b + 0.chr
          @sock.send_bytes("Q".b + Wire.be32(body.bytesize + 4) + body)
          drain
        end
        nil
      end

      #: (String, Array[untyped]) -> Array[Hash[String, untyped]]
      def execute(sql, binds)
        # several statements in one string (a migration's execute): the
        # simple protocol, which allows them
        # (only for raw SQL the app wrote: see $rusp_sql_multi; anywhere else
        # the extended protocol refuses a second statement)
        if binds.empty? && $rusp_sql_multi && PG.multi_statement?(sql)
          exec(sql)
          return SQLite::Database.row_list
        end
        super(sql, binds)
      end

      # ---- catalog --------------------------------------------------------

      #: (String) -> Array[Hash[String, untyped]]
      def table_xinfo(table)
        rows = execute("SELECT a.attname AS name, format_type(a.atttypid, a.atttypmod) AS sql_type, a.attnotnull AS notnull, " \
                       "pg_get_expr(d.adbin, d.adrelid) AS dflt, a.attgenerated AS gen, " \
                       "(SELECT 1 FROM pg_index i WHERE i.indrelid = a.attrelid AND i.indisprimary AND a.attnum = ANY(i.indkey)) AS pk " \
                       "FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum " \
                       "WHERE a.attrelid = to_regclass(?) AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum", [DB.quote_name(table)])
        out = SQLite::Database.row_list
        rows.each do |r|
          st = r["sql_type"].to_s
          d = r["dflt"]
          gen = r["gen"].to_s
          h = SQLite::Database.new_row
          h["name"] = r["name"].to_s
          h["type"] = PG.rusp_type(st)
          h["sql_type"] = st
          h["notnull"] = r["notnull"].to_i
          h["pk"] = r["pk"].nil? ? 0 : 1
          h["hidden"] = gen.empty? ? 0 : 3
          h["generated"] = gen.empty? ? "" : SQLText.unwrap(d.to_s)
          h["dflt_value"] = gen.empty? ? PG.default_literal(d.nil? ? "" : d.to_s, d.nil?) : nil
          out << h
        end
        out
      end

      #: () -> Array[String]
      def table_names
        execute("SELECT tablename AS name FROM pg_tables WHERE schemaname = current_schema() ORDER BY tablename", [""].first(0)).map { |r| r["name"].to_s }
      end

      #: (String) -> Array[Array[String]]
      def index_list(table)
        out = [[""]].first(0)
        execute("SELECT ic.relname AS name, ix.indisunique AS uniq, pg_get_expr(ix.indpred, ix.indrelid) AS pred, " \
                "array_to_string(ARRAY(SELECT a.attname FROM unnest(ix.indkey) WITH ORDINALITY k(n, o) " \
                "JOIN pg_attribute a ON a.attrelid = ix.indrelid AND a.attnum = k.n ORDER BY k.o), ',') AS cols " \
                "FROM pg_index ix JOIN pg_class ic ON ic.oid = ix.indexrelid " \
                "WHERE ix.indrelid = to_regclass(?) AND NOT ix.indisprimary ORDER BY ic.relname", [DB.quote_name(table)]).each do |r|
          row = [r["name"].to_s, r["uniq"].to_i == 1 ? "1" : "0", r["pred"].to_s]
          r["cols"].to_s.split(",").each { |c| row << c }
          out << row
        end
        out
      end

      #: (String) -> Array[Hash[String, untyped]]
      def foreign_keys(table)
        rows = execute("SELECT con.conname AS name, a.attname AS from_col, cl.relname AS to_table, af.attname AS to_col, con.confdeltype AS del " \
                       "FROM pg_constraint con JOIN pg_class cl ON cl.oid = con.confrelid " \
                       "JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = con.conkey[1] " \
                       "JOIN pg_attribute af ON af.attrelid = con.confrelid AND af.attnum = con.confkey[1] " \
                       "WHERE con.contype = 'f' AND con.conrelid = to_regclass(?) ORDER BY con.conname", [DB.quote_name(table)])
        out = SQLite::Database.row_list
        rows.each do |r|
          h = SQLite::Database.new_row
          h["name"] = r["name"].to_s
          h["from"] = r["from_col"].to_s
          h["table"] = r["to_table"].to_s
          h["to"] = r["to_col"].to_s
          h["on_delete"] = case r["del"].to_s
                           when "c" then "CASCADE"
                           when "n" then "SET NULL"
                           when "r" then "RESTRICT"
                           when "d" then "SET DEFAULT"
                           else "NO ACTION"
                           end
          out << h
        end
        out
      end

      #: (String) -> Array[Array[String]]
      def check_constraints(table)
        out = [[""]].first(0)
        execute("SELECT conname AS name, pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE contype = 'c' AND conrelid = to_regclass(?) ORDER BY conname",
                [DB.quote_name(table)]).each do |r|
          d = SQLText.unwrap(SQLText.unwrap(r["def"].to_s.sub(/\ACHECK\s*/, "")))
          out << [r["name"].to_s, d]
        end
        out
      end
    end

    # A SELECT/WITH/INSERT/UPDATE/DELETE (no DDL, no transaction control):
    # may be pipelined, and forgets no statements. Worked out once per
    # statement (rpipe).
    #: (Rusp::SQLite::Statement) -> bool
    def self.plain_dml?(st)
      k = st.rpipe
      if k < 0
        h = st.rtranslated.lstrip[0, 6].to_s.upcase
        k = h.start_with?("SELECT") || h.start_with?("WITH") || h == "INSERT" || h == "UPDATE" || h == "DELETE" ? 1 : 0
        st.rpipe = k
      end
      k == 1
    end

    #: (String, String, String) -> void
    def self.kv(body, k, v)
      body << k.b << 0.chr << v.b << 0.chr
      nil
    end

    # ErrorResponse / NoticeResponse fields by their one-letter codes.
    #: (String) -> Hash[String, String]
    def self.fields(msg)
      out = DBConfig.str_table
      p = 0
      n = msg.bytesize
      while p < n
        c = msg.getbyte(p).to_i
        break if c == 0
        v = Wire.cstr(msg, p + 1)
        out[c.chr] = Wire.utf8(v.dup)
        p += v.bytesize + 2
      end
      out
    end

    # PBKDF2-HMAC-SHA256, 32 bytes: Rusp::BCrypt's C loop when compiled,
    # HMACs in Ruby under an interpreter (whose FFI passes no buffers).
    #: (String, String, Integer) -> String
    def self.pbkdf2(password, salt, iters)
      if Native::INTERPRETED
        u = Crypto.hmac_sha256(password, salt.b + Wire.be32(1))
        t = u
        i = 1
        while i < iters
          u = Crypto.hmac_sha256(password, u)
          t = Wire.xor(t, u)
          i += 1
        end
        return t
      end
      buf = IO::Buffer.new(32)
      BCrypt.rusp_pbkdf2_sha256(password, password.bytesize, salt, salt.bytesize, iters, buf, 32)
      buf.get_string(0, 32).b
    end

    # A bind value as the text the server parses for a parameter of type `oid`.
    def self.encode(v, oid)
      return nil if v.nil?
      if v == true
        return oid == BOOL ? "t" : "1"
      elsif v == false
        return oid == BOOL ? "f" : "0"
      elsif v.is_a?(Integer)
        return (v != 0 ? "t" : "f") if oid == BOOL
        return v.to_s
      elsif v.is_a?(Float)
        return v.to_i.to_s if (oid == INT8 || oid == INT4 || oid == INT2) && v == v.floor && v.abs < 9.0e18
        return v.to_s
      elsif v.is_a?(String)
        return "\\x" + v.unpack1("H*").to_s if oid == BYTEA
        return v
      elsif v.is_a?(Time)
        return v.utc.strftime("%Y-%m-%d %H:%M:%S")
      end
      v.to_s
    end

    # Several statements in one string? (a ';' with more SQL after it,
    # outside quotes)
    #: (String) -> bool
    def self.multi_statement?(sql)
      return false unless sql.include?(";")
      s = sql.strip
      i = 0
      n = s.bytesize
      while i < n
        c = s.getbyte(i).to_i
        if c == 39 || c == 34
          j = s.index(c.chr, i + 1)
          i = j.nil? ? n : j + 1
          next
        end
        if c == 36 # $$ bodies (functions): do not split
          return true if s.index("$$", i)
        end
        return true if c == 59 && i < n - 1 && !s.byteslice(i + 1, n - i - 1).to_s.strip.empty?
        i += 1
      end
      false
    end

    # PostgreSQL's format_type as Rusp's column type names (the ones
    # SQLite migrations declare), which the ORM casts by.
    #: (String) -> String
    def self.rusp_type(t)
      case t
      when "integer", "bigint", "smallint" then "INTEGER"
      when "boolean" then "BOOLEAN"
      when "double precision", "real" then "REAL"
      when "bytea" then "BLOB"
      when "text" then "TEXT"
      when "date" then "date"
      when "json", "jsonb" then "json"
      when "character varying" then "varchar"
      else
        return "REAL" if t.start_with?("numeric")
        return "datetime" if t.start_with?("timestamp")
        return "time" if t.start_with?("time")
        return "varchar(" + t[18..].to_s.delete(")") + ")" if t.start_with?("character varying(")
        return "varchar" if t.start_with?("character")
        t
      end
    end

    # A column default from pg_get_expr as the SQL literal PRAGMA table_info
    # would show: '...'::type -> '...', true -> 1, nextval(...) -> nil.
    def self.default_literal(d, none)
      return nil if none || d.empty?
      return nil if d.start_with?("nextval(")
      return "1" if d == "true"
      return "0" if d == "false"
      s = d
      if s.start_with?("'")
        e = s.rindex("'::")
        s = s[0, e + 1].to_s if e && e > 0
        return s
      end
      s = s[1, s.size - 2].to_s if s.start_with?("(") && s.end_with?(")") && s.match?(/\A\(-?[\d.]+\)\z/)
      s = s.sub(/::[a-z ]+\z/, "") if s.match?(/\A-?[\d.]+::/)
      s
    end
  end

  module DB
    #: (Rusp::DBConfig) -> Rusp::RemoteDB
    def self.open_postgresql(cfg)
      PG::Connection.new(cfg)
    end
  end
end
