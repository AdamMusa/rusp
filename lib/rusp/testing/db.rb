# The database half of Rusp's test support, for apps that use
# Rusp::Record (`rusp test` loads it when the app has models or
# migrations): a fresh database per run, a clean slate per test, fixtures,
# and assertions about enqueued jobs and delivered mail.
module Rusp
  module TestDB
    FIXTURE_IDS = {}

    # A fresh database for this run: in memory unless RUSP_TEST_DATABASE
    # names a file (which is deleted first), with every migration applied
    # and the job queue's table created.
    def self.prepare
      path = ENV["RUSP_TEST_DATABASE"].to_s
      if path.empty?
        path = ":memory:"
      else
        [path, path + "-wal", path + "-shm"].each { |f| File.delete(f) if File.exist?(f) }
      end
      DB.disconnect!
      DB.path = path
      Rusp.migrate!
      Jobs.setup!
    end

    # Isolation between tests: every table emptied (and its id sequence
    # reset), so each test starts from the fixtures alone. A transaction
    # per test is not used: SQLite does not nest BEGIN, and the app's own
    # `transaction` blocks must keep working inside a test.
    def self.reset
      tables = DB.execute("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name <> 'schema_migrations'")
      DB.execute("PRAGMA foreign_keys = OFF")
      tables.each { |r| DB.execute("DELETE FROM " + DB.quote_name(r["name"].to_s)) }
      has_seq = !DB.execute("SELECT name FROM sqlite_master WHERE name = 'sqlite_sequence'").empty?
      DB.execute("DELETE FROM sqlite_sequence") if has_seq
      DB.execute("PRAGMA foreign_keys = ON")
      Rusp::DELIVERIES.clear
    end

    # One fixture row (generated from test/fixtures/*.yml by `rusp test`).
    # Timestamps are filled in when the table has them.
    def self.insert(table, label, id, cols, vals)
      names = cols.dup
      values = vals.dup
      existing = DB.columns(table)
      now = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
      ["created_at", "updated_at"].each do |ts|
        if existing.include?(ts) && !names.include?(ts)
          names << ts
          values << now
        end
      end
      names.unshift("id")
      values.unshift(id.to_s)
      DB.execute("INSERT INTO " + DB.quote_name(table) + " (" + names.map { |c| DB.quote_name(c) }.join(", ") +
                 ") VALUES (" + names.map { "?" }.join(", ") + ")", values)
      FIXTURE_IDS[table + "/" + label] = id
    end

    def self.fixture_id(table, label)
      id = FIXTURE_IDS[table + "/" + label.to_s]
      raise ArgumentError, "no fixture #{label.inspect} in test/fixtures/#{table}.yml" if id.nil?
      id
    end

    # [[class_name, args], ...] of jobs waiting in the queue.
    def self.enqueued
      DB.execute("SELECT class_name, args FROM rusp_jobs WHERE status = 'ready' ORDER BY id").map do |r|
        [r["class_name"].to_s, r["args"].to_s]
      end
    end
  end

  class TestCase
    # ---- jobs -----------------------------------------------------------------

    # assert_enqueued(NoteCreatedJob)            at least one waiting
    # assert_enqueued(NoteCreatedJob, count: 2)  exactly two
    # assert_enqueued(NoteCreatedJob, args: { "note_id" => 1 })
    def assert_enqueued(job, count: nil, args: nil)
      name = job.is_a?(String) ? job : job.name.to_s
      list = TestDB.enqueued.select { |j| j[0] == name }
      list = list.select { |j| JSON.parse(j[1]) == JSON.parse(JSON.generate(args)) } unless args.nil?
      if count.nil?
        assert(!list.empty?, "Expected #{name} to be enqueued#{args.nil? ? "" : " with #{JSON.generate(args)}"}; queue: #{enqueued_jobs.map { |j| j[0] }.inspect}")
      else
        assert(list.size == count, "Expected #{count} #{name} job(s) enqueued, found #{list.size}")
      end
    end

    # assert_enqueued_jobs 1 { ... } | assert_enqueued_jobs 2, only: MyJob
    def assert_enqueued_jobs(n, only: nil)
      name = only.nil? ? "" : only.name.to_s
      before = TestDB.enqueued.count { |j| name.empty? || j[0] == name }
      r = yield
      got = TestDB.enqueued.count { |j| name.empty? || j[0] == name } - before
      assert(got == n, "Expected #{n} #{name.empty? ? "" : name + " "}job(s) to be enqueued, got #{got}")
      r
    end

    def assert_no_enqueued_jobs(only: nil)
      name = only.nil? ? "" : only.name.to_s
      before = TestDB.enqueued.count { |j| name.empty? || j[0] == name }
      r = yield
      got = TestDB.enqueued.count { |j| name.empty? || j[0] == name } - before
      assert(got == 0, "Expected no #{name.empty? ? "" : name + " "}jobs to be enqueued, got #{got}")
      r
    end

    def assert_no_enqueued(job)
      name = job.is_a?(String) ? job : job.name.to_s
      n = TestDB.enqueued.count { |j| j[0] == name }
      assert(n == 0, "Expected no #{name} jobs enqueued, found #{n}")
    end

    # [[class_name, args_json], ...]
    def enqueued_jobs
      TestDB.enqueued
    end

    # Runs every waiting job now (scheduled ones too), until the queue is
    # empty; jobs a job enqueues run as well. Answers how many ran.
    def perform_enqueued_jobs
      n = 0
      while n < 10_000
        DB.execute("UPDATE rusp_jobs SET run_at = 0 WHERE status = 'ready'")
        break unless Jobs.work_one
        n += 1
      end
      Jobs.flush_done
      n
    end

    # ---- mail -------------------------------------------------------------------

    # Messages delivered so far in this test (RUSP_MAIL_DELIVERY=test).
    def deliveries
      Rusp::DELIVERIES
    end

    # assert_emails(1) { NotesMailer.new.created(note).deliver_now }
    def assert_emails(n)
      before = Rusp::DELIVERIES.size
      r = yield
      got = Rusp::DELIVERIES.size - before
      assert(got == n, "Expected #{n} email(s) to be delivered, got #{got}")
      r
    end

    def assert_no_emails
      before = Rusp::DELIVERIES.size
      r = yield
      got = Rusp::DELIVERIES.size - before
      assert(got == 0, "Expected no email to be delivered, got #{got}")
      r
    end

    # The mail waiting in the job queue (deliver_later): for each, the
    # mailer action ("PasswordsMailer#reset") and its arguments as text.
    #: () -> Array[Array[String]]
    def enqueued_emails
      out = [["", ""]].first(0)
      TestDB.enqueued.each do |j|
        next unless j[0].end_with?("MailDeliveryJob")
        a = JSON.parse(j[1])
        a = a[0] if a.is_a?(Array)
        out << (a.is_a?(Hash) ? [a["mailer"].to_s, a["mailer_args"].to_s] : ["", ""])
      end
      out
    end

    # assert_enqueued_emails 1 (waiting now) | assert_enqueued_emails(2) { ... } (enqueued by the block)
    def assert_enqueued_emails(n)
      if block_given?
        before = enqueued_emails.size
        r = yield
        got = enqueued_emails.size - before
        assert(got == n, "Expected #{n} email(s) to be enqueued, got #{got}")
        return r
      end
      got = enqueued_emails.size
      assert(got == n, "Expected #{n} email(s) to be enqueued, got #{got}")
      nil
    end

    def assert_no_enqueued_emails
      before = block_given? ? enqueued_emails.size : 0
      r = block_given? ? yield : nil
      got = enqueued_emails.size - before
      assert(got == 0, "Expected no email to be enqueued, got #{got}")
      r
    end

    # assert_enqueued_email_with PasswordsMailer, :reset, args: [user]
    # (waiting now, or enqueued by the block)
    def assert_enqueued_email_with(mailer, method, args: nil, params: nil, queue: nil)
      want = mailer.name.to_s + "#" + method.to_s
      key = args.nil? ? nil : Rusp.mailer_args_key(args.is_a?(Array) ? args : [args])
      before = block_given? ? enqueued_emails.size : 0
      r = block_given? ? yield : nil
      list = enqueued_emails.drop(before).select { |e| e[0] == want && (key.nil? || e[1] == key) }
      assert(!list.empty?, "Expected #{want}#{key.nil? ? "" : " with #{args.inspect}"} to be enqueued; " \
                           "enqueued: #{enqueued_emails.map { |e| e[0] }.inspect}")
      r
    end
  end
end
