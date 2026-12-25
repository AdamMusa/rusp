# Full-text search: SQLite FTS5, PostgreSQL text search, MySQL FULLTEXT.
#
#   class Post < ApplicationRecord
#     searchable :title, :body                 # tokenize: "porter unicode61" (SQLite), language: "english" (PostgreSQL)
#   end
#
#   Post.search("coffee grinder")              # every word must match, ranked best first
#   Post.published.search("cof", prefix: true).limit(10)
#
# SQLite: the index is an external-content FTS5 table (`posts_fts`) kept
# in step by triggers, so every write path (save, update_all, delete_all,
# raw SQL, other processes) updates it. PostgreSQL: a GIN index over
# to_tsvector(language, the columns), queried with @@ and ranked with
# ts_rank. MySQL: a FULLTEXT index, queried with MATCH ... AGAINST in
# boolean mode. Either way the index is created, or remade when the column
# list changes, at boot after the migrations; the servers keep it current
# themselves.
#
# `rusp build` passes -D RUSP_SEARCH=false when no model of the app is
# searchable: the index setup is then folded away.
RUSP_SEARCH = true unless defined?(RUSP_SEARCH)

module Rusp
  class SearchDef
    attr_reader :owner, :columns, :tokenize, :language
    def initialize(owner, columns, tokenize, language)
      @owner = owner
      @columns = columns
      @tokenize = tokenize
      @language = language
    end
  end

  SEARCHABLES = []
  SEARCH_READY = {}

  class Record
    def self.searchable(*cols, tokenize: "porter unicode61", language: "english")
      list = [""]
      list.clear
      cols.each { |c| list << c.to_s }
      lang = language.to_s
      raise ArgumentError, "searchable language: a text search configuration name (english, simple, french, ...)" unless lang.match?(/\A[a-z_]+\z/)
      SEARCHABLES << SearchDef.new(name.to_s, list, tokenize.to_s, lang)
      nil
    end

    def self.search_def
      chain = Record.chain(self)
      SEARCHABLES.find { |s| chain.include?(s.owner) }
    end

    def self.search(query, prefix: false)
      all.search(query, prefix: prefix)
    end

    def self.search_table
      table_name + "_fts"
    end

    # Creates the FTS table and triggers for every searchable model (and
    # rebuilds the index when the table is new or its columns changed).
    def self.ensure_search_indexes!
      return nil unless RUSP_SEARCH
      SEARCHABLES.each do |s|
        klass = Record.model_class(s.owner)
        DB.transaction { klass.ensure_search_index!(s) }
        SEARCH_READY[s.owner] = true
      end
      nil
    end

    # Once per process before the first search, in case the boot did not
    # set the index up (RUSP_MIGRATE=0, a table created later).
    def self.ensure_search_ready(s)
      return unless RUSP_SEARCH
      return if SEARCH_READY.key?(s.owner)
      DB.transaction { ensure_search_index!(s) }
      SEARCH_READY[s.owner] = true
    end

    def self.ensure_search_index!(s)
      return ensure_server_search_index!(s) if DB.kind > 0
      t = table_name
      return false unless DB.table_exists?(t)
      fts = t + "_fts"
      have = DB.table_exists?(fts) ? DB.columns(fts) : [""].first(0)
      fresh = false
      if have != s.columns
        DB.execute("DROP TABLE IF EXISTS " + DB.quote_name(fts)) unless have.empty?
        ["ai", "ad", "au"].each { |x| DB.execute("DROP TRIGGER IF EXISTS " + DB.quote_name(fts + "_" + x)) }
        DB.execute("CREATE VIRTUAL TABLE " + DB.quote_name(fts) + " USING fts5(" + s.columns.map { |c| DB.quote_name(c) }.join(", ") +
                   ", content=" + DB.quote(t) + ", content_rowid='id', tokenize=" + DB.quote(s.tokenize) + ")")
        fresh = true
      end
      cols = s.columns.map { |c| DB.quote_name(c) }.join(", ")
      newv = s.columns.map { |c| "new." + DB.quote_name(c) }.join(", ")
      oldv = s.columns.map { |c| "old." + DB.quote_name(c) }.join(", ")
      qf = DB.quote_name(fts)
      del = "INSERT INTO " + qf + "(" + qf + ", rowid, " + cols + ") VALUES ('delete', old.id, " + oldv + ");"
      ins = "INSERT INTO " + qf + "(rowid, " + cols + ") VALUES (new.id, " + newv + ");"
      qt = DB.quote_name(t)
      DB.execute("CREATE TRIGGER IF NOT EXISTS " + DB.quote_name(fts + "_ai") + " AFTER INSERT ON " + qt + " BEGIN " + ins + " END")
      DB.execute("CREATE TRIGGER IF NOT EXISTS " + DB.quote_name(fts + "_ad") + " AFTER DELETE ON " + qt + " BEGIN " + del + " END")
      DB.execute("CREATE TRIGGER IF NOT EXISTS " + DB.quote_name(fts + "_au") + " AFTER UPDATE ON " + qt + " BEGIN " + del + " " + ins + " END")
      DB.execute("INSERT INTO " + qf + "(" + qf + ") VALUES ('rebuild')") if fresh
      fresh
    end

    # PostgreSQL / MySQL: an index named after the table and a digest of
    # the columns (and language), so a changed column list replaces it.
    def self.ensure_server_search_index!(s)
      t = table_name
      return false unless DB.table_exists?(t)
      name = t + "_fts_" + Digest::SHA256.hexdigest(s.columns.join(",") + "/" + s.language)[0, 10]
      names = DB.index_list(t).map { |ix| ix[0].to_s }
      return false if names.include?(name)
      names.each do |old|
        next unless old.start_with?(t + "_fts_")
        DB.execute(DB.kind == 1 ? "DROP INDEX IF EXISTS " + DB.quote_name(old) : "DROP INDEX " + DB.quote_name(old) + " ON " + DB.quote_name(t))
      end
      if DB.kind == 1
        DB.execute("CREATE INDEX " + DB.quote_name(name) + " ON " + DB.quote_name(t) + " USING gin ((" + Record.pg_tsvector(s, "") + "))")
      else
        DB.execute("CREATE FULLTEXT INDEX " + DB.quote_name(name) + " ON " + DB.quote_name(t) + " (" + s.columns.map { |c| DB.quote_name(c) }.join(", ") + ")")
      end
      true
    end

    # to_tsvector('english', coalesce("title", '') || ' ' || ...): the
    # expression the GIN index is built on, which a query must repeat.
    #: (Rusp::SearchDef, String) -> String
    def self.pg_tsvector(s, table_prefix)
      parts = s.columns.map { |c| "coalesce(" + table_prefix + DB.quote_name(c) + "::text, '')" }
      "to_tsvector('" + s.language + "', " + parts.join(" || ' ' || ") + ")"
    end

    # Search words as letters and digits only (what both servers index):
    # safe to put in the query text, and no operator syntax gets through.
    def self.search_words(q)
      q.to_s.split(/\s+/).map { |w| w.gsub(/[^\p{Alnum}_]/, "") }.reject(&:empty?)
    end

    # User input -> an FTS5 query that cannot be a syntax error: every word
    # quoted, all words required (prefix: true also matches word starts).
    def self.fts_query(q, prefix)
      words = q.to_s.split(/\s+/).reject(&:empty?)
      words.map { |w| "\"" + w.gsub("\"", "\"\"") + "\"" + (prefix ? "*" : "") }.join(" ")
    end
  end

  class Relation
    def search(query, prefix: false)
      s = @klass.search_def
      raise Error, "#{model_name} is not searchable (add `searchable :col, ...`)" if s.nil?
      @klass.ensure_search_ready(s)
      return server_search(s, query, prefix) if DB.kind > 0
      q = Record.fts_query(query, prefix)
      return none if q.empty?
      fts = DB.quote_name(@klass.search_table)
      r = spawn
      r.add_join("INNER JOIN " + fts + " ON " + fts + ".rowid = " + @klass.quoted_table + ".\"id\"")
      r.add_where(fts + " MATCH ?", [q])
      r.set_rank("bm25(" + fts + ")")
      r
    end

    # PostgreSQL: to_tsvector(...) @@ to_tsquery(...), ranked by ts_rank;
    # MySQL: MATCH (...) AGAINST (... IN BOOLEAN MODE), ranked by relevance.
    def server_search(s, query, prefix)
      words = Record.search_words(query)
      return none if words.empty?
      r = spawn
      qt = @klass.quoted_table + "."
      if DB.kind == 1
        tsq = words.map { |w| "'" + w + "'" + (prefix ? ":*" : "") }.join(" & ")
        vec = Record.pg_tsvector(s, qt)
        r.add_where(vec + " @@ to_tsquery('" + s.language + "', ?)", [tsq])
        r.set_rank("ts_rank(" + vec + ", to_tsquery('" + s.language + "', '" + tsq.gsub("'", "''") + "')) DESC")
      else
        cols = s.columns.map { |c| qt + DB.quote_name(c) }.join(", ")
        bq = words.map { |w| "+" + w + (prefix ? "*" : "") }.join(" ")
        r.add_where("MATCH (" + cols + ") AGAINST (? IN BOOLEAN MODE)", [bq])
        r.set_rank("MATCH (" + cols + ") AGAINST ('" + bq + "' IN BOOLEAN MODE) DESC")
      end
      r
    end
  end
end
