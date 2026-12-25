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
# A response that sets a cookie, shows a flash or holds the session's CSRF
# token is sent but not kept: it belongs to one viewer, whatever the key.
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

    #: (String, String, String, Integer) -> void
    def initialize(body, gzip, content_type, version)
      @body = body
      @gzip = gzip
      @content_type = content_type
      @version = version
    end

    #: () -> Integer
    def bytes
      @body.bytesize + @gzip.bytesize + 128
    end
  end

  module PageCache
    ENTRIES = {} #: Hash[String, Rusp::PageEntry]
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
      false
    end

    #: (Rusp::PageEntry) -> void
    def rusp_page_send(e)
      r = @response
      r.status = 200
      r.content_type = e.content_type
      req = @request
      if !req.nil? && !e.gzip.empty? && Gzip.accepts?(req)
        r.body = e.gzip
        h = r.headers
        h["Content-Encoding"] = "gzip"
        h["Vary"] = "Accept-Encoding"
      else
        r.body = e.body
        r.headers["Vary"] = "Accept-Encoding"
      end
      @performed = true
    end

    # Is this response one viewer's? It sets a cookie, shows a flash, or
    # holds the session's CSRF token (a page keyed without the viewer would
    # hand that token -- and with it forged requests -- to the next one).
    # Such a response is sent but never kept.
    #: (Rusp::Response, String) -> bool
    def rusp_page_personal?(r, body)
      return true if r.sets_cookies?
      f = @flash
      return true if f && f.any?
      s = @session
      return false if s.nil?
      t = s["_csrf_token"]
      !t.nil? && !t.to_s.empty? && body.include?(t.to_s)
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
      return if rusp_page_personal?(r, body)
      body = Escape.fit(body) # kept until the database moves: its size, not the room it grew
      ct = r.content_type
      # text compresses; images and other binaries are already compressed
      text = ct.start_with?("text/") || ct.include?("json") || ct.include?("javascript") || ct.include?("xml")
      e = PageEntry.new(body, text && body.bytesize > 256 ? Gzip.compress(body, 6) : "", ct, @rusp_page_version.to_i)
      PageCache.store(key, e)
      rusp_page_send(e)
    end
  end
end
