# Rusp::PageCache -- whole responses kept per worker process and served
# again while the database has not changed, in plain and gzip form:
#
#   class RoomsController < ApplicationController
#     before_action :require_authentication, :set_room   # fresh, every request
#
#     def show
#       return if cache_page("room:#{@room.id}:#{current_user.id}")
#       @messages = ...                                   # only on a miss
#     end
#   end
#
# The key names everything the page depends on besides the database (the
# viewer, the room, the query). The entry also records the database version
# (Rusp::DB.version) read when the action asked: a commit by any worker or
# any other program changes it, so a hit is never older than the queries the
# request already ran (authentication and authorization stay per request;
# only the rendering is reused). A miss renders as usual; the response is
# kept if it is a 200 and the version did not move while it rendered, so a
# page that raced a write is never stored under the old version.
#
# SQLite only, one database: PostgreSQL and MySQL have no such version,
# nor does any other database of a multi-database app, so cache_page always
# misses there (nothing would ever invalidate an entry).
#
# Only the body and its type are kept, never headers or cookies (a hit
# runs the request's own before_actions, and their cookies, again). A
# response whose rendering set a cookie, or that shows a flash, is sent
# but not kept: it belongs to one viewer, whatever the key.
#
# The session's CSRF token (csrf_meta_tags, form fields) is not kept
# either: the stored page has a hole wherever it appeared, and each hit
# fills it with that request's own token (a page keyed without the viewer
# used to hand one viewer's token -- and with it forged requests -- to the
# next). In the gzip form the token goes in as a stored (uncompressed)
# deflate block between parts compressed apart, so no compressed byte
# depends on it (BREACH needs the secret inside the compression), and a hit
# costs a copy and a CRC combination, no compression.
#
# The gzip form is made once per entry and sent to clients that accept it.
# Memory is bounded (RUSP_PAGE_CACHE_MB, default 16 MiB per process; 0
# turns the cache off): the oldest entries go first.
module Rusp
  class PageEntry
    attr_reader :body #: String
    attr_reader :gzip #: String
    attr_reader :content_type #: String
    attr_reader :version #: Integer
    # A page with the CSRF token taken out: its pieces (the token goes
    # between two), their deflate parts, CRC-32s and lengths. Empty for a
    # page without one (body and gzip are then the page).
    attr_reader :segs #: Array[String]
    attr_reader :zsegs #: Array[String]
    attr_reader :crcs #: Array[Integer]
    # The gzip trailer's CRC for any token of tok_len bytes: crc_base (the
    # page with zeros in the holes) and crc_op (see Gzip.crc_op_add).
    attr_accessor :tok_len #: Integer
    attr_accessor :crc_base #: Integer
    attr_accessor :crc_op #: String

    #: (String, String, String, Integer, Array[String], Array[String], Array[Integer]) -> void
    def initialize(body, gzip, content_type, version, segs, zsegs, crcs)
      @body = body
      @gzip = gzip
      @content_type = content_type
      @version = version
      @segs = segs
      @zsegs = zsegs
      @crcs = crcs
      @tok_len = -1
      @crc_base = 0
      @crc_op = ""
    end

    # Precomputes the trailer's CRC pieces for tokens of `len` bytes.
    #: (Integer) -> void
    def prepare_crc(len)
      zeros = "\x00".b * len
      base = Gzip.crc32(filled(zeros))
      op = ""
      after = 0
      i = @segs.size - 1
      while i >= 1
        after += @segs[i].bytesize
        op = Gzip.crc_op_add(op, after)
        after += len
        i -= 1
      end
      @tok_len = len
      @crc_base = base
      @crc_op = op
    end

    #: () -> bool
    def holes?
      !@segs.empty?
    end

    #: () -> Integer
    def bytes
      n = @body.bytesize + @gzip.bytesize + 128
      @segs.each { |s| n += s.bytesize + 16 }
      @zsegs.each { |s| n += s.bytesize + 16 }
      n
    end

    # The page with `token` in every hole.
    #: (String) -> String
    def filled(token)
      n = token.bytesize * @segs.size + 64
      @segs.each { |s| n += s.bytesize }
      out = String.new(capacity: n)
      i = 0
      @segs.each do |s|
        out << token if i > 0
        out << s
        i += 1
      end
      out
    end

    GZ_HEAD = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03".b

    # The gzip form with `token` in every hole: the parts compressed at
    # store time, a stored block holding the token between two, the CRC-32
    # combined from the parts' and the token's.
    #: (String) -> String
    def filled_gzip(token)
      tl = token.bytesize
      tcrc = tl == @tok_len ? 0 : Gzip.crc32(token)
      stored = "\x00".b + PageEntry.le16(tl) + PageEntry.le16(tl ^ 0xffff) + token.b
      n = GZ_HEAD.bytesize + stored.bytesize * @segs.size + 64
      @zsegs.each { |z| n += z.bytesize }
      out = String.new(capacity: n)
      out << GZ_HEAD
      crc = 0
      total = 0
      i = 0
      fast = tl == @tok_len
      while i < @zsegs.size
        if i > 0
          out << stored
          crc = Gzip.crc32_combine(crc, tcrc, tl) unless fast
          total += tl
        end
        out << @zsegs[i]
        n = @segs[i].bytesize
        crc = i == 0 ? @crcs[0] : Gzip.crc32_combine(crc, @crcs[i], n) unless fast
        total += n
        i += 1
      end
      crc = Gzip.crc_apply(@crc_base, @crc_op, token) if fast
      out << PageEntry.le32(crc) << PageEntry.le32(total)
      out
    end

    #: (Integer) -> String
    def self.le16(v)
      (v & 255).chr.b + ((v >> 8) & 255).chr.b
    end

    #: (Integer) -> String
    def self.le32(v)
      (v & 255).chr.b + ((v >> 8) & 255).chr.b + ((v >> 16) & 255).chr.b + ((v >> 24) & 255).chr.b
    end
  end

  module PageCache
    ENTRIES = {} # key => Rusp::PageEntry (a constant's type comes from its value)
    $rusp_page_cache_bytes = 0
    $rusp_page_cache_budget = -1
    $rusp_page_cache_version = 0 # the version of every entry

    #: () -> Integer
    def self.budget
      b = $rusp_page_cache_budget
      return b if b >= 0
      e = ENV["RUSP_PAGE_CACHE_MB"].to_s
      b = e.empty? ? 16 * 1024 * 1024 : e.to_i * 1024 * 1024
      $rusp_page_cache_budget = b
      b
    end

    #: (Integer) -> void
    def self.budget=(bytes)
      $rusp_page_cache_budget = bytes
    end

    #: (String) -> Rusp::PageEntry?
    def self.lookup(key)
      ENTRIES[key]
    end

    # Every entry is stored under the version current when it was stored,
    # so once the database has moved on none of them can be served again:
    # they go as soon as an entry of a newer version comes in (a busy
    # writer otherwise filled the whole budget with dead pages in every
    # worker: a chat app's message posting, docs/performance-memory.md).
    #: (String, Rusp::PageEntry) -> void
    def self.store(key, entry)
      if entry.version != $rusp_page_cache_version
        PageCache.clear unless ENTRIES.empty?
        $rusp_page_cache_version = entry.version
      end
      old = ENTRIES[key]
      $rusp_page_cache_bytes -= old.bytes if old
      ENTRIES.delete(key) if old
      size = entry.bytes
      budget = PageCache.budget
      return if size > budget
      if $rusp_page_cache_bytes + size > budget
        ENTRIES.keys.each do |k|
          break if $rusp_page_cache_bytes + size <= budget
          x = ENTRIES[k]
          $rusp_page_cache_bytes -= x.bytes if x
          ENTRIES.delete(k)
        end
      end
      ENTRIES[key] = entry
      $rusp_page_cache_bytes += size
    end

    #: () -> void
    def self.clear
      ENTRIES.clear
      $rusp_page_cache_bytes = 0
    end
  end

  class Controller
    # Answers the cached response for `key` and returns true when it is
    # current; otherwise returns false and keeps this action's response
    # (when it is a 200) for the next request.
    #: (String) -> bool
    def cache_page(key)
      return false if PageCache.budget == 0
      # Only SQLite has the version counter that invalidates entries:
      # PostgreSQL and MySQL answer 0 (a page would be served unchanged
      # after any write: deleted messages, revoked access), and with several
      # databases it is the current one's alone. There, nothing is cached.
      return false if DB.kind > 0 || $rusp_multi_db
      v = DB.version
      e = PageCache.lookup(key)
      if e && e.version == v
        rusp_page_send(e)
        return true
      end
      @rusp_page_key = key
      @rusp_page_version = v
      @rusp_page_cookies = @response.cookie_count # (the before_actions' cookies: a hit sets them too)
      false
    end

    #: (Rusp::PageEntry) -> void
    def rusp_page_send(e)
      r = @response
      r.status = 200
      r.content_type = e.content_type
      req = @request
      gz = !req.nil? && Gzip.accepts?(req) && (e.holes? ? !e.zsegs.empty? : !e.gzip.empty?)
      if RUSP_SESSIONS
        if e.holes?
          tok = form_authenticity_token # this request's own (made now if its session has none)
          r.body = gz ? e.filled_gzip(tok) : e.filled(tok)
        else
          r.body = gz ? e.gzip : e.body
        end
      else
        r.body = gz ? e.gzip : e.body # (no session in this build: no token to fill in)
      end
      h = r.headers
      h["Content-Encoding"] = "gzip" if gz
      h["Vary"] = "Accept-Encoding"
      @performed = true
    end

    # Is this response one viewer's? Its rendering set a cookie, or it shows
    # a flash. Such a response is sent but never kept. (The CSRF token is
    # taken out instead: rusp_page_holes.)
    #: (Rusp::Response) -> bool
    def rusp_page_personal?(r)
      c = @rusp_page_cookies
      return true if r.cookie_count > (c.nil? ? 0 : c.to_i)
      if RUSP_SESSIONS
        f = @flash
        f ? f.any? : false
      else
        false
      end
    end

    # The body cut at every occurrence of the session's CSRF token ([] when
    # it holds none).
    #: (String) -> Array[String]
    def rusp_page_holes(body)
      out = [""]
      out.clear
      if RUSP_SESSIONS
        s = @session
        return out if s.nil?
        t = s["_csrf_token"].to_s
        return out if t.bytesize < 16 || !body.include?(t)
        body.split(t, -1).each { |piece| out << piece }
      end
      out
    end

    # After the action: keep the response if it may be (see cache_page).
    #: () -> void
    def rusp_page_store
      key = @rusp_page_key
      return if key.nil?
      @rusp_page_key = nil
      r = @response
      return unless r.status == 200
      return if DB.batch_open? # it may show a group commit's rows before their COMMIT
      return unless DB.version == @rusp_page_version
      body = r.body
      return if rusp_page_personal?(r)
      ct = r.content_type
      # text compresses; images and other binaries are already compressed
      text = ct.start_with?("text/") || ct.include?("json") || ct.include?("javascript") || ct.include?("xml")
      zip = text && body.bytesize > 256
      segs = rusp_page_holes(body)
      none = [""]
      none.clear
      crcs = [0]
      crcs.clear
      e = if segs.empty?
            # (kept until the database moves: its size, not the room it grew;
            # the pieces of a page with holes are slices, already their size)
            PageEntry.new(Escape.fit(body), zip ? Gzip.compress(body, 6) : "", ct, @rusp_page_version.to_i, segs, none, crcs)
          else
            segs.each { |s| crcs << Gzip.crc32(s) }
            pe = PageEntry.new("", "", ct, @rusp_page_version.to_i, segs, zip ? Gzip.deflate_parts(segs, 6) : none, crcs)
            ss = @session
            tl = ss.nil? ? 0 : ss["_csrf_token"].to_s.bytesize
            pe.prepare_crc(tl) if tl > 0 && !pe.zsegs.empty?
            pe
          end
      PageCache.store(key, e)
      rusp_page_send(e)
    end
  end
end
