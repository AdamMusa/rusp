# Full-text search on SQLite FTS5.
#
#   class Post < ApplicationRecord
#     searchable :title, :body                 # tokenize: "porter unicode61" by default
#   end
#
#   Post.search("coffee grinder")              # ranked best first (bm25)
#   Post.published.search("cof", prefix: true).limit(10)
#
# The index is an external-content FTS5 table (`posts_fts`) kept in step
# by triggers, so every write path (save, update_all, delete_all, raw SQL,
# other processes) updates it. It is created, or rebuilt when the column
# list changes, at boot after the migrations.
module Facet
  class SearchDef
    attr_reader :owner, :columns, :tokenize
    def initialize(owner, columns, tokenize)
      @owner = owner
      @columns = columns
      @tokenize = tokenize
    end
  end

  SEARCHABLES = []
  SEARCH_READY = {}

  class Record
    def self.searchable(*cols, tokenize: "porter unicode61")
      list = [""]
      list.clear
      cols.each { |c| list << c.to_s }
      SEARCHABLES << SearchDef.new(name.to_s, list, tokenize.to_s)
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
      SEARCHABLES.each do |s|
        klass = Record.model_class(s.owner)
        DB.transaction { klass.ensure_search_index!(s) }
        SEARCH_READY[s.owner] = true
      end
      nil
    end

    # Once per process before the first search, in case the boot did not
    # set the index up (FACET_MIGRATE=0, a table created later).
    def self.ensure_search_ready(s)
      return if SEARCH_READY.key?(s.owner)
      DB.transaction { ensure_search_index!(s) }
      SEARCH_READY[s.owner] = true
    end

    def self.ensure_search_index!(s)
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
      q = Record.fts_query(query, prefix)
      return none if q.empty?
      fts = DB.quote_name(@klass.search_table)
      r = spawn
      r.add_join("INNER JOIN " + fts + " ON " + fts + ".rowid = " + @klass.quoted_table + ".\"id\"")
      r.add_where(fts + " MATCH ?", [q])
      r.set_rank("bm25(" + fts + ")")
      r
    end
  end
end
