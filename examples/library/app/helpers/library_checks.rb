# Scenarios that exercise the data layer, each returning a Hash of
# observations. GET /checks/:name runs one and renders it as JSON;
# test/record_feature_test.rb asserts on the values.
module LibraryChecks
  def self.run(name)
    case name
    when "associations" then associations
    when "dependents" then dependents
    when "eager_loading" then eager_loading
    when "joined_includes" then joined_includes
    when "scopes" then scopes
    when "enums" then enums
    when "dirty" then dirty
    when "conveniences" then conveniences
    when "queries" then queries
    when "batches" then batches
    when "transactions" then transactions
    when "locking" then locking
    when "counters" then counters
    when "search" then search
    when "validator" then validator
    when "mass_assignment" then mass_assignment
    when "soft_deletes" then soft_deletes
    when "query_cache" then query_cache
    when "qc_leak_read" then qc_leak_read
    when "qc_leak_write" then qc_leak_write
    when "inverse" then inverse
    when "lone_writes" then lone_writes
    when "lone_write_one" then { "id" => Tag.create!(name: "lone one " + uid).id }
    when "lone_batched" then lone_batched
    when "int_cast" then int_cast
    when "relation_arrays" then relation_arrays
    when "relation_enumerable" then relation_enumerable
    else { "error" => "unknown check #{name}" }
    end
  end

  # Strong parameters: a required-but-not-permitted table cannot be
  # mass-assigned (a client could otherwise add id/admin/type fields).
  def self.mass_assignment
    body = "author[name]=Mass&author[id]=987654&author[biography]=b"
    req = Rusp::Parser.new(8192, 4096).parse(("POST /authors HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/x-www-form-urlencoded\r\n" \
                                               "Content-Length: #{body.bytesize}\r\n\r\n" + body).b, 0)
    pr = Rusp::Params.new(req, nil)
    raised = begin
      Author.new(pr.require(:author))
      "no"
    rescue Rusp::ForbiddenAttributesError
      "yes"
    end
    a = Author.new(pr.require(:author).permit(:name))
    nul = Author.create!(name: "admin\0x" + uid)
    back = Author.find(nul.id).name.to_s
    t0 = Time.now
    dummy = Rusp::BCrypt.dummy_verify("whatever")
    { "dummy_verify" => dummy, "dummy_cost" => Rusp::BCrypt.cost($rusp_bcrypt_dummy), "nul_kept" => back.start_with?("admin\0x"), "unpermitted_raises" => raised, "permitted_name" => a.name.to_s, "id_assigned" => !a.id.nil?,
      "permitted?" => pr.require(:author).permitted?, "permit_bang" => pr.require(:author).permit!.permitted? }
  end

  def self.soft_deletes
    u = uid
    m = Member.create!(name: "Soft " + u)
    keep = Member.create!(name: "Kept " + u)
    ids = [m.id, keep.id]
    m.destroy
    found = true
    begin
      Member.find(m.id)
    rescue Rusp::RecordNotFound
      found = false
    end
    out = {
      "deleted?" => m.deleted?, "trashed?" => m.trashed?, "callbacks" => m.destroy_calls,
      "visible" => Member.where(id: ids).pluck(:name), "find" => found,
      "with_deleted" => Member.with_deleted.where(id: ids).count,
      "only_deleted" => Member.only_deleted.where(id: ids).pluck(:name),
      "row_kept" => Member.unscoped.where(id: m.id).count
    }
    m.destroy
    out["second_destroy_callbacks"] = m.destroy_calls
    m.restore
    out["restored_visible"] = Member.where(id: m.id).count
    out["restored_deleted?"] = m.deleted?
    m.really_destroy!
    out["really_gone"] = Member.with_deleted.where(id: m.id).count
    keep.destroy
    Member.restore_all
    out["restore_all"] = Member.where(id: keep.id).count
    out
  end

  # A relation answers Array methods from its records: the first call
  # loads them (one query), the rest use that list.
  def self.relation_arrays
    u = uid
    a = author("Arrays " + u)
    b1 = book(a, "A1 " + u, pages: 10)
    b2 = book(a, "A2 " + u, pages: 20)
    b3 = book(a, "A3 " + u, pages: 30)
    book(a, "A4 " + u, pages: 40)
    rel = Book.where(author_id: a.id).order(:pages)
    pages = ->(list) { list.map { |b| b.nil? ? nil : b.pages } }
    q0 = Rusp::DB.query_count
    first = rel[0]
    out = {
      "lazy" => q0 == Rusp::DB.query_count - 1, "loaded" => rel.loaded?, "same_record" => rel[0].equal?(first),
      "index" => first.pages, "negative" => rel[-1].pages, "range" => pages.call(rel[1..2]), "endless" => pages.call(rel[2..]),
      "start_length" => pages.call(rel[1, 2]), "past_end" => rel[4].nil?, "negative_past_start" => rel[-5].nil?,
      "range_past_end" => rel[5..].nil?, "range_at_end" => rel[4..].to_a.size, "slice" => rel.slice(1).pages,
      "slice_range" => pages.call(rel.slice(0..1)),
      "plus" => pages.call(rel + Book.where(id: b1.id)), "minus" => pages.call(rel - [Book.find(b1.id)]),
      "and" => pages.call(rel & Book.where(id: [b2.id, b3.id])), "or" => pages.call(rel | [Book.find(b1.id)]),
      "intersect" => rel.intersect?([Book.find(b2.id)]), "intersect_none" => rel.intersect?(Book.where(id: -1)),
      "sample" => rel.to_a.include?(rel.sample), "shuffle" => pages.call(rel.shuffle).sort,
      "reverse" => pages.call(rel.reverse), "rotate" => pages.call(rel.rotate), "rotate_back" => pages.call(rel.rotate(-1)),
      "compact" => rel.compact.size, "index_of" => rel.index(Book.find(b3.id)), "index_block" => rel.index { |b| b.pages > 15 },
      "index_missing" => rel.index(Book.new), "rindex_block" => rel.rindex { |b| b.pages < 35 },
      "split" => rel.split(Book.find(b2.id)).map { |g| pages.call(g) }, "split_block" => rel.split { |b| b.pages == 30 }.map { |g| pages.call(g) },
      "in_groups_of" => rel.in_groups_of(3).map { |g| pages.call(g) }, "in_groups_of_short" => rel.in_groups_of(3, false).map { |g| pages.call(g) },
      "in_groups" => rel.in_groups(3).map { |g| pages.call(g) }, "to_fs_db" => rel.to_fs(:db) == rel.map { |b| b.id }.join(","),
      "to_formatted_s" => rel.to_formatted_s(:db) == rel.to_fs(:db), "to_fs" => rel.to_fs.start_with?("[#<Book id: "), # rusp:disable rusp/deprecated
      "length" => rel.length, "as_json" => rel.as_json(only: [:pages])
    }
    out["one_load"] = rel[0].equal?(first)
    tags = Tag.where(name: [1, 2, 3].map { |i| "arr#{i}-" + u }).order(:name)
    [3, 1, 2].each { |i| Tag.create!(name: "arr#{i}-" + u) }
    out["join"] = tags.join(", ")
    out["join_plain"] = tags.join
    out["to_sentence"] = tags.to_sentence
    out["to_sentence_two"] = tags.limit(2).to_sentence
    out["to_sentence_one"] = tags.limit(1).to_sentence
    out["to_sentence_none"] = tags.none.to_sentence
    out["to_sentence_or"] = tags.to_sentence(last_word_connector: " or ")
    out["to_xml"] = Book.where(id: b1.id).select(:id, :title, :pages, :created_at, :publisher_id).to_xml
    out["to_xml_none"] = Book.none.to_xml
    out["none_index"] = Book.none[0].nil?
    out["none_to_fs_db"] = Book.none.to_fs(:db)
    out["inspect_loaded"] = rel.inspect
    many = author("Inspect " + u)
    12.times { |i| book(many, "I#{i} " + u, pages: i + 1) }
    fresh = Book.where(author_id: many.id).order(:pages)
    q1 = Rusp::DB.query_count
    out["inspect_many"] = fresh.inspect
    out["inspect_queries"] = Rusp::DB.query_count - q1
    out["inspect_not_loaded"] = !fresh.loaded?
    out["inspect_limit"] = fresh.limit(2).inspect
    out["inspect_none"] = Book.none.inspect
    out["inspect_association"] = a.books.order(:pages).limit(1).inspect
    out["no_method"] = begin
      Book.where(author_id: a.id).title
      "no error"
    rescue NoMethodError => e
      e.message
    end
    out
  end

  # Enumerable over a relation: blocks run over the loaded records; the
  # calls without a block keep their SQL (count, sum(:col), first(n),
  # select(:col), find(id)).
  def self.relation_enumerable
    u = uid
    a = author("Enum " + u)
    b1 = book(a, "E1 " + u, pages: 10, status: "published")
    book(a, "E2 " + u, pages: 20)
    b3 = book(a, "E3 " + u, pages: 30, status: "published")
    rel = Book.where(author_id: a.id).order(:pages)
    q0 = Rusp::DB.query_count
    loaded = rel.to_a
    out = {
      "lazy" => Rusp::DB.query_count - q0, "map" => rel.map { |b| b.pages }, "collect" => rel.collect { |b| b.pages }, "flat_map" => rel.flat_map { |b| [b.pages, 0] },
      "filter_map" => rel.filter_map { |b| b.pages if b.pages > 10 },
      "select_block" => rel.select { |b| b.pages > 10 }.map { |b| b.pages }, "filter" => rel.filter { |b| b.pages < 30 }.map { |b| b.pages },
      "reject" => rel.reject { |b| b.pages > 10 }.map { |b| b.pages }, "find_block" => rel.find { |b| b.pages > 10 }.pages,
      "detect" => rel.detect { |b| b.pages > 20 }.pages, "find_all" => rel.find_all { |b| b.pages > 10 }.size,
      "each_with_index" => (l = []; rel.each_with_index { |b, i| l << b.pages * i }; l),
      "each_slice" => (l = []; rel.each_slice(2) { |s| l << s.size }; l),
      "each_with_object" => rel.each_with_object([]) { |b, acc| acc << b.pages },
      "group_by" => rel.group_by { |b| b.status }.transform_values { |l| l.size },
      "index_by" => rel.index_by { |b| b.pages }.transform_values { |b| b.id == b1.id },
      "sum_block" => rel.sum { |b| b.pages }, "min_by" => rel.min_by { |b| -b.pages }.pages, "max_by" => rel.max_by { |b| -b.pages }.pages,
      "sort_by" => rel.sort_by { |b| -b.pages }.map { |b| b.pages },
      "partition" => rel.partition { |b| b.pages > 15 }.map { |l| l.size },
      "inject" => rel.inject(0) { |s, b| s + b.pages }, "reduce" => rel.reduce(1) { |s, b| s + b.pages },
      "include" => rel.include?(Book.find(b3.id)), "member" => rel.member?(Book.find(b3.id)),
      "to_a" => rel.to_a.size, "entries" => rel.entries.size, "count_block" => rel.count { |b| b.pages > 10 },
      "any_block" => rel.any? { |b| b.pages > 25 }, "none_block" => rel.none? { |b| b.pages > 25 },
      "all_block" => rel.all? { |b| b.pages > 5 }, "one_block" => rel.one? { |b| b.pages > 25 },
      "many_block" => rel.many? { |b| b.pages > 15 }, "uniq" => rel.uniq { |b| b.status }.size,
      "tally" => rel.map { |b| b.status }.tally, "each_cons" => (l = []; rel.each_cons(2) { |p| l << p.size }; l),
      "zip" => rel.zip([1, 2, 3]).map { |p| p[1] }, "min" => rel.min.pages, "max" => rel.max.pages,
      "sort" => rel.sort.map { |b| b.pages }, "take_while" => rel.take_while { |b| b.pages < 30 }.size,
      "first" => rel.first.pages, "second" => rel.second.pages, "third" => rel.third.pages, "last" => rel.last.pages,
      "first_n" => rel.first(2).map { |b| b.pages }, "last_n" => rel.last(2).map { |b| b.pages },
      "take_n" => rel.take(2).size, "size" => rel.size, "length" => rel.length, "count" => rel.count,
      "empty" => rel.empty?, "any" => rel.any?, "none" => rel.none?, "many" => rel.many?, "one" => rel.one?
    }
    out["one_load"] = rel.to_a.equal?(loaded)
    fresh = Book.where(author_id: a.id)
    q1 = Rusp::DB.query_count
    out["sql_count"] = fresh.count
    out["sql_sum"] = fresh.sum(:pages)
    out["sql_first_n"] = fresh.order(:pages).first(2).map { |b| b.pages }
    out["sql_select"] = fresh.select(:id).order(:id).first.attributes.keys
    out["sql_find"] = fresh.find(b3.id).pages
    out["sql_where"] = fresh.where(status: :published).map { |b| b.pages }.sort
    out["sql_include"] = fresh.include?(Book.find(b1.id))
    out["sql_include_other"] = fresh.include?(Book.where.not(author_id: a.id).first)
    out["sql_not_loaded"] = !fresh.loaded?
    out
  end

  # The query cache of an action: one query for a repeated find, separate
  # records, emptied by a write.
  def self.query_cache
    a = author("Cache " + uid)
    x1 = Author.find(a.id)
    q0 = Rusp::DB.query_count
    x2 = Author.find(a.id)
    x5 = Author.where(id: a.id).to_a.first
    x6 = Author.where(id: a.id).to_a.first
    repeat = Rusp::DB.query_count - q0
    x1.name = "changed in memory"
    x3 = Author.find(a.id)
    q1 = Rusp::DB.query_count
    a.update!(name: "Cache renamed " + uid)
    x4 = Author.find(a.id)
    {
      "repeat_queries" => repeat,
      "same_object" => x1.equal?(x2) || x5.equal?(x6),
      "copy_isolated" => x3.name != "changed in memory",
      "after_write_name" => x4.name.start_with?("Cache renamed"),
      "after_write_queries" => Rusp::DB.query_count - q1
    }
  end

  # Two requests: nothing read in one is answered from the cache in the next.
  def self.qc_leak_author
    Author.find_by(name: "QC Leak") || Author.create!(name: "QC Leak", biography: "start")
  end

  def self.qc_leak_read
    { "biography" => qc_leak_author.biography.to_s }
  end

  def self.qc_leak_write
    v = "bio " + uid
    Rusp::DB.execute("UPDATE authors SET biography = ? WHERE name = ?", [v, "QC Leak"])
    { "biography" => v }
  end

  # inverse_of inferred (Author has_many :books / Book belongs_to :author),
  # a belongs_to target kept on create, a new record's has_many empty.
  def self.inverse
    a = author("Inverse " + uid)
    b = a.books.create!(title: "Inverse " + uid)
    q0 = Rusp::DB.query_count
    created_back = b.author.equal?(a)
    created_queries = Rusp::DB.query_count - q0
    list = a.books.to_a
    q1 = Rusp::DB.query_count
    loaded_back = list.map { |x| x.author.equal?(a) }.uniq
    loaded_queries = Rusp::DB.query_count - q1
    r = Review.new(book: b, rating: 3, body: "kept")
    r.save!
    q2 = Rusp::DB.query_count
    kept = r.book.equal?(b)
    kept_queries = Rusp::DB.query_count - q2
    n = Author.new(name: "New " + uid)
    q3 = Rusp::DB.query_count
    new_size = n.books.to_a.size
    new_queries = Rusp::DB.query_count - q3
    {
      "created_back" => created_back, "created_queries" => created_queries,
      "loaded_back" => loaded_back, "loaded_queries" => loaded_queries,
      "kept" => kept, "kept_queries" => kept_queries,
      "new_size" => new_size, "new_queries" => new_queries
    }
  end

  def self.uid
    (Time.now.to_f * 1_000_000).to_i.to_s + "-" + rand(1_000_000).to_s
  end

  def self.author(name = nil)
    Author.create!(name: name || "Author " + uid)
  end

  def self.book(author, title, **attrs)
    b = Book.new(title: title, author_id: author.id)
    b.assign_attributes(attrs) unless attrs.empty?
    b.save!
    b
  end

  def self.associations
    u = uid
    a = author("Ursula " + u)
    b1 = book(a, "Left Hand " + u, pages: 300)
    b2 = book(a, "Dispossessed " + u, pages: 400)
    t1 = Tag.create!(name: "scifi-" + u)
    t2 = Tag.create!(name: "classic-" + u)
    b1.tags << t1
    b1.tags << t2
    b2.tags << t1
    cat = Category.create!(name: "Fiction " + u)
    b1.categories << cat
    cat.books << b2
    Review.create!(book_id: b1.id, rating: 5, body: "great")
    Review.create!(book_id: b2.id, rating: 4, body: "good")
    c1 = Comment.create!(body: "on a book", commentable: b1)
    c2 = Comment.new(body: "on an author")
    c2.commentable = a
    c2.save!
    pub = Publisher.create!(name: "Ace " + u)
    b1.update!(publisher: pub)
    found = Comment.find(c1.id)
    {
      "author_books" => a.books.order(:id).pluck(:title),
      "author_book_ids" => a.book_ids == [b1.id, b2.id],
      "book_author" => b1.author.name,
      "book_tags" => b1.tags.order(:name).pluck(:name),
      "tag_books" => t1.books.count,
      "author_tags" => a.tags.distinct.count,
      "author_reviews" => a.reviews.pluck(:rating).sort,
      "book_categories" => b2.categories.pluck(:name),
      "category_books" => cat.books.count,
      "commentable_type" => found.commentable_type,
      "commentable_title" => found.commentable.title,
      "author_comments" => a.comments.pluck(:body),
      "book_comments" => b1.comments.count,
      "publisher_books" => pub.books.pluck(:title),
      "book_publisher" => Book.find(b1.id).publisher.name,
      "build_sets_fk" => a.books.build(title: "x").author_id == a.id,
      "untag" => b1.tags.delete(t2).count
    }
  end

  def self.dependents
    u = uid
    a = author
    b = book(a, "Doomed " + u)
    t = Tag.create!(name: "doomed-" + u)
    b.tags << t
    cat = Category.create!(name: "Cat " + u)
    b.categories << cat
    r = Review.create!(book_id: b.id, rating: 3, body: "meh")
    c = Comment.create!(body: "bye", commentable: b)
    ac = Comment.create!(body: "author note", commentable: a)
    pub = Publisher.create!(name: "Pub " + u)
    b2 = book(a, "Survivor " + u, publisher_id: pub.id)
    pub.destroy
    nullified = Book.find(b2.id).publisher_id.nil?
    b.destroy
    out = {
      "book_gone" => !Book.exists?(b.id),
      "reviews_destroyed" => !Review.exists?(r.id),
      "taggings_deleted" => Tagging.where(book_id: b.id).count,
      "tag_kept" => Tag.exists?(t.id),
      "join_rows" => Rusp::DB.execute("SELECT COUNT(*) AS n FROM books_categories WHERE book_id = ?", [b.id])[0]["n"],
      "category_kept" => Category.exists?(cat.id),
      "comment_destroyed" => !Comment.exists?(c.id),
      "nullified" => nullified
    }
    a.destroy
    out["author_books_destroyed"] = !Book.exists?(b2.id)
    out["author_comments_deleted"] = !Comment.exists?(ac.id)
    out
  end

  def self.eager_loading
    u = uid
    a1 = author("Eager A " + u)
    a2 = author("Eager B " + u)
    tag = Tag.create!(name: "eager-" + u)
    6.times do |i|
      b = book(i.even? ? a1 : a2, "Eager #{i} " + u)
      b.tags << tag
      Review.create!(book_id: b.id, rating: 1 + i % 5, body: "r")
      Comment.create!(body: "c", commentable: b)
    end
    scope = Book.where("title LIKE ?", "Eager % " + u).order(:id)
    q0 = Rusp::DB.query_count
    books = scope.includes(:author, :tags, :reviews, comments: :commentable).to_a
    names = books.map { |b| b.author.name }
    tags = books.map { |b| b.tags.to_a.size }
    reviews = books.map { |b| b.reviews.size }
    commentables = books.map { |b| b.comments.to_a.map { |c| c.commentable.title } }
    with_includes = Rusp::DB.query_count - q0
    q1 = Rusp::DB.query_count
    scope.to_a.each { |b| b.author.name; b.tags.to_a; b.reviews.size }
    without = Rusp::DB.query_count - q1
    q2 = Rusp::DB.query_count
    authors = Author.where(id: [a1.id, a2.id]).includes(books: :tags).order(:id).to_a
    nested = authors.map { |x| x.books.to_a.map { |b| b.tags.to_a.size }.sum }
    nested_queries = Rusp::DB.query_count - q2
    {
      "records" => books.size,
      "authors" => names.uniq.size,
      "tags_each" => tags.uniq,
      "reviews_each" => reviews.uniq,
      "commentables" => commentables.map(&:size).uniq,
      "queries_with_includes" => with_includes,
      "queries_without" => without,
      "nested" => nested,
      "nested_queries" => nested_queries
    }
  end

  # includes of plain belongs_to associations by LEFT OUTER JOIN (all
  # conditions qualified), the fallback to a separate query when a string
  # fragment is present, and nested paths below a joined association.
  def self.joined_includes
    u = uid
    a = author("Joined A " + u)
    a2 = author("Joined B " + u)
    pub = Publisher.create!(name: "Pub " + u)
    b1 = book(a, "J1 " + u, publisher_id: pub.id)
    b2 = book(a, "J2 " + u)
    b3 = book(a2, "J3 " + u, publisher_id: pub.id)
    ids = [b1.id, b2.id, b3.id]
    q0 = Rusp::DB.query_count
    books = Book.where(id: ids).includes(:author, :publisher).order(:id).to_a
    joined = Rusp::DB.query_count - q0
    q1 = Rusp::DB.query_count
    authors = books.map { |b| b.author.name }
    publishers = books.map { |b| b.publisher.nil? ? "" : b.publisher.name }
    shared = books[0].publisher.equal?(books[2].publisher) && books[0].author.equal?(books[1].author)
    clean = books.all? { |b| b.persisted? && !b.changed? && b.author.persisted? && !b.author.changed? }
    reads = Rusp::DB.query_count - q1
    q2 = Rusp::DB.query_count
    page = Book.where(id: ids).includes(:author).order(id: :desc).limit(2).offset(1).to_a
    paged = Rusp::DB.query_count - q2
    q3 = Rusp::DB.query_count
    fb = Book.where("title LIKE ?", "J% " + u).includes(:author).order(:id).to_a
    fb_names = fb.map { |b| b.author.name }
    fallback = Rusp::DB.query_count - q3
    q4 = Rusp::DB.query_count
    nested = Book.where(id: ids).includes(author: :books).order(:id).to_a
    nested_counts = nested.map { |b| b.author.books.size }
    nested_queries = Rusp::DB.query_count - q4
    {
      "joined_queries" => joined,
      "reads_after" => reads,
      "authors" => authors,
      "publishers" => publishers,
      "shared" => shared,
      "clean" => clean,
      "paged" => page.map { |b| b.title[0, 2] + ":" + b.author.name[0, 8] },
      "paged_queries" => paged,
      "fallback_names" => fb_names,
      "fallback_queries" => fallback,
      "nested" => nested_counts,
      "nested_queries" => nested_queries,
      "uid" => u
    }
  end

  def self.scopes
    u = uid
    a = author("Scoped " + u)
    book(a, "S1 " + u, pages: 50, price: 5.0, status: "published")
    book(a, "S2 " + u, pages: 500, price: 25.0, status: "published")
    book(a, "S3 " + u, pages: 800, price: 8.0)
    mine = Book.where(author_id: a.id)
    {
      "published" => mine.published.count,
      "class_level" => Book.published.where(author_id: a.id).count,
      "chained" => mine.published.longer_than(100).pluck(:title),
      "class_method" => mine.cheap.order(:id).pluck(:title),
      "class_method_arg" => mine.cheap(30).count,
      "scope_then_class_method" => mine.published.cheap.pluck(:title),
      "recent" => mine.recent.limit(1).pluck(:title),
      "multiline" => mine.featured_first.titled.count,
      "prolific" => Author.prolific.where(id: a.id).count,
      "named" => Author.named("Scoped " + u).alphabetical.count,
      "not_published" => mine.not_published.pluck(:title)
    }
  end

  def self.enums
    a = author
    b = book(a, "Enum " + uid)
    out = { "default" => b.status, "draft?" => b.draft?, "statuses" => Book.statuses }
    b.published!
    out["after_bang"] = Book.find(b.id).status
    out["published?"] = b.published?
    out["stored"] = Book.where(id: b.id).pick(:status)
    out["raw"] = b.read_attribute("status")
    out["where_symbol"] = Book.where(id: b.id, status: :published).count
    out["where_string"] = Book.where(id: b.id).where(status: "draft").count
    out["scope"] = Book.published.where(id: b.id).count
    out["json"] = b.as_json["status"]
    b.status = "archived"
    out["assigned"] = b.status
    out["changes"] = b.changes["status"]
    b.save!
    out["group"] = Book.where(author_id: a.id).group(:status).count
    begin
      b.status = "bogus"
      out["invalid"] = "accepted"
    rescue ArgumentError => e
      out["invalid"] = e.message
    end
    out
  end

  def self.dirty
    a = author
    b = book(a, "Dirty " + uid, pages: 10)
    out = { "fresh_changed" => b.changed?, "previous_on_create" => b.previous_changes.key?("title") }
    b.title = b.title
    out["same_value"] = b.changed?
    b.title = "Renamed"
    b.pages = "20"
    out["changed"] = b.changed.sort
    out["changes"] = b.changes
    out["title_was"] = b.title_was
    out["title_changed?"] = b.title_changed?
    out["attribute_was"] = b.attribute_was(:pages)
    out["cast"] = b.pages
    b.save!
    out["after_save_changed"] = b.changed?
    out["saved_change_to_title?"] = b.saved_change_to_title?
    out["saved_change_to_attribute?"] = b.saved_change_to_attribute?(:pages)
    out["previous_changes"] = b.previous_changes["title"]
    b.pages = 30
    b.pages = 20
    out["reverted"] = b.changed?
    b.title = "Again"
    b.restore_attributes
    out["restored"] = b.title
    b.title = "Later"
    out["previous_after_assign"] = b.saved_change_to_attribute(:title) # what the save wrote, not the later assignment
    out["before_last_save"] = b.attribute_before_last_save(:title).to_s
    b.restore_attributes
    b.save!
    out["saved_nothing"] = b.saved_changes?
    out
  end

  def self.conveniences
    u = uid
    a = author("Conv " + u)
    t1 = Tag.find_or_create_by(name: "foc-" + u)
    t2 = Tag.find_or_create_by(name: "foc-" + u)
    init = Tag.find_or_initialize_by(name: "foi-" + u)
    foc = Tag.where(name: "first-" + u).first_or_create
    b = book(a, "Conv " + u, views: 5, price: 10.0)
    b.increment!(:views)
    b.increment!(:views, 10)
    b.toggle!(:featured)
    stamp = b.updated_at
    b.update_columns(updated_at: "2000-01-01 00:00:00")
    b.touch
    b.update_column(:title, "  spaced  ")
    reread = Book.find(b.id)
    {
      "find_or_create_same" => t1.id == t2.id,
      "find_or_create_count" => Tag.where(name: "foc-" + u).count,
      "find_or_initialize_new" => init.new_record?,
      "find_or_initialize_name" => init.name,
      "first_or_create" => foc.persisted?,
      "views" => reread.views,
      "featured" => reread.featured?,
      "touched" => reread.updated_at != "2000-01-01 00:00:00" && !stamp.nil?,
      "update_column_skips_callbacks" => reread.title,
      "exists_id" => Book.exists?(b.id),
      "exists_missing" => Book.exists?(-1),
      "exists_kw" => Book.exists?(title: "  spaced  ")
    }
  end

  def self.queries
    u = uid
    a = author("Query " + u)
    other = author("Other " + u)
    book(a, "Q1 " + u, pages: 100, price: 10.0, status: "published")
    book(a, "Q2 " + u, pages: 200, price: 20.0)
    q3 = book(a, "Q3 " + u, pages: 300, price: 30.0, status: "published")
    q3.tags << Tag.create!(name: "query-" + u)
    mine = Book.where(author_id: a.id)
    {
      "sum" => mine.sum(:pages),
      "average" => mine.average(:price),
      "minimum" => mine.minimum(:pages),
      "maximum" => mine.maximum(:pages),
      "count_col" => mine.count(:price),
      "group_sum" => mine.group(:status).sum(:pages),
      "distinct_authors" => Book.where(author_id: [a.id, other.id]).distinct.pluck(:author_id),
      "select" => mine.select(:id, :title).order(:id).first.attributes.keys.sort,
      "pluck_multi" => mine.order(:id).pluck(:title, :pages).first,
      "joins" => Book.joins(:author).where(authors: { name: "Query " + u }).count,
      "joins_string_cond" => Book.joins(:author).where("authors.name = ?", "Query " + u).count,
      "left_joins" => Author.left_joins(:books).where(id: [a.id, other.id]).where(books: { id: nil }).pluck(:name),
      "joins_through" => Author.joins(:tags).where(id: a.id).count,
      "or" => mine.where(pages: 100).or(mine.where(pages: 300)).count,
      "where_not" => mine.where.not(pages: 100).count,
      "not_in" => mine.where.not(pages: [100, 200]).pluck(:pages),
      "range" => mine.where(pages: 150..300).count,
      "exclusive_range" => mine.where(pages: 100...300).count,
      "endless_range" => mine.where(pages: 200..).count,
      "subquery" => Book.where(author_id: Author.where(name: "Query " + u).select(:id)).count,
      "having" => Book.where(author_id: [a.id, other.id]).group(:author_id).having("COUNT(*) > ?", 1).count.size,
      "limit_offset" => mine.order(:pages).limit(1).offset(1).pluck(:pages),
      "last" => mine.order(:pages).last.pages,
      "none" => mine.none.count,
      "rewhere" => mine.where(pages: 100).rewhere(pages: 200).count
    }
  end

  def self.batches
    u = uid
    a = author("Batch " + u)
    7.times { |i| book(a, "B#{i} " + u, views: 0) }
    mine = Book.where(author_id: a.id)
    seen = []
    mine.find_each(batch_size: 3) { |b| seen << b.id }
    sizes = []
    mine.find_in_batches(batch_size: 3) { |list| sizes << list.size }
    rels = 0
    mine.in_batches(of: 2) do |rel|
      rel.update_all(views: 9)
      rels += 1
    end
    { "find_each" => seen.size, "unique" => seen.uniq.size, "batch_sizes" => sizes, "in_batches" => rels,
      "updated" => mine.where(views: 9).count }
  end

  def self.transactions
    u = uid
    a = author("Tx " + u)
    before = Book.where(author_id: a.id).count
    begin
      Book.transaction do
        book(a, "tx1 " + u)
        raise Rusp::Error, "abort"
      end
    rescue Rusp::Error
      nil
    end
    after_raise = Book.where(author_id: a.id).count
    Book.transaction do
      book(a, "outer " + u)
      begin
        Book.transaction(requires_new: true) do
          book(a, "inner " + u)
          raise Rusp::Error, "inner fails"
        end
      rescue Rusp::Error
        nil
      end
    end
    nested = Book.where(author_id: a.id).pluck(:title).sort
    Rusp.transaction do
      book(a, "silent " + u)
      raise Rusp::Rollback
    end
    silent = Book.where(author_id: a.id, title: "silent " + u).count
    boom = Book.new(title: "explode", author_id: a.id)
    raised = ""
    begin
      boom.save
    rescue Rusp::Error => e
      raised = e.message
    end
    commits_before = Book::COMMITS.size
    inside = 0
    Book.transaction do
      book(a, "commit " + u)
      inside = Book::COMMITS.size - commits_before
    end
    {
      "before" => before,
      "after_raise" => after_raise,
      "nested" => nested,
      "silent_rollback" => silent,
      "after_save_raised" => raised,
      "after_save_rolled_back" => Book.where(author_id: a.id, title: "explode").count,
      "rolled_back_record_new" => boom.new_record?,
      "rolled_back_id" => boom.id.nil?,
      "after_commit_waits" => inside,
      "after_commit_ran" => Book::COMMITS.size - commits_before,
      "depth" => Rusp::DB.transaction_depth
    }
  end

  # A save that writes one row runs as its statement's own transaction
  # (Record#rusp_lone_write?), also when it holds its persisted parents;
  # a new parent is saved with it, in one transaction.
  def self.lone_writes
    b = book(author, "Lone " + uid)
    t = Tag.create!(name: "lone " + uid)
    n0 = Rusp::DB.transaction_count
    tg = Tagging.new(book: b, tag: t)
    tg.save!
    tg.update!(tag: t)
    held = Rusp::DB.transaction_count - n0
    fresh = Tag.new(name: "lone new " + uid)
    n1 = Rusp::DB.transaction_count
    tg2 = Tagging.new(book: b, tag: fresh)
    tg2.save!
    {
      "with_saved_parents" => held,
      "with_a_new_parent" => Rusp::DB.transaction_count - n1,
      "new_parent_saved" => fresh.persisted?,
      "rows" => Tagging.where(book_id: b.id).count
    }
  end

  # A lone write (Tag: no callbacks, no autosave) after a write-heavy
  # spell: it joins the pass's group commit like any other transaction.
  def self.lone_batched
    t = Tag.create!(name: "lone batched " + uid)
    { "batched" => Rusp::DB.batch_open?, "saved" => t.persisted? }
  end

  # Record.cast of an INTEGER column: text that is a whole number (an
  # optional sign, ASCII digits, spaces around) becomes one; anything else
  # stays as given.
  def self.int_cast
    ["7", "-3", "+5", " 12 ", "  ", "5a", "-", "1.5", "\u0663"].map { |t| Rusp::Record.cast("INTEGER", t) }
  end

  def self.locking
    a = author
    b = book(a, "Lock " + uid)
    first = Book.find(b.id)
    second = Book.find(b.id)
    first.update!(title: "first wins")
    stale = ""
    begin
      second.update(title: "second loses")
    rescue Rusp::StaleObjectError => e
      stale = e.class.name
    end
    { "lock_version" => Book.find(b.id).lock_version, "stale" => stale, "title" => Book.find(b.id).title,
      "stale_destroy" => (begin; second.destroy; "destroyed"; rescue Rusp::StaleObjectError; "stale"; end) }
  end

  def self.counters
    a = author
    b1 = book(a, "C1 " + uid)
    b2 = book(a, "C2 " + uid)
    after_create = Author.find(a.id).books_count
    Author.find(a.id).update_columns(updated_at: "2000-01-01 00:00:00")
    b3 = book(a, "C3 " + uid)
    touched = Author.find(a.id).updated_at != "2000-01-01 00:00:00"
    b3.destroy
    after_destroy = Author.find(a.id).books_count
    other = author
    b2.update!(author_id: other.id)
    moved = [Author.find(a.id).books_count, Author.find(other.id).books_count]
    Review.create!(book_id: b1.id, rating: 2, body: "x")
    Review.create!(book_id: b1.id, rating: 3, body: "y")
    Comment.create!(body: "poly", commentable: b1)
    Comment.create!(body: "poly", commentable: a)
    Author.update_counters(a.id, books_count: 40)
    Author.reset_counters(a.id, :books)
    {
      "after_create" => after_create,
      "touched_parent" => touched,
      "after_destroy" => after_destroy,
      "moved" => moved,
      "reviews_count" => Book.find(b1.id).reviews_count,
      "book_comments_count" => Book.find(b1.id).comments_count,
      "author_comments_count" => Author.find(a.id).comments_count,
      "reset" => Author.find(a.id).books_count
    }
  end

  def self.search
    u = uid
    a = author
    book(a, "Coffee roasting at home " + u, summary: "Beans, heat and patience: coffee coffee coffee.")
    book(a, "A history of tea " + u, summary: "Leaves, with a single mention of coffee.")
    b = book(a, "Gardening " + u, summary: "Soil and seeds.")
    b.update!(summary: "Soil, seeds and espresso grounds")
    scoped = Book.where(author_id: a.id)
    {
      "ranked" => scoped.search("coffee").pluck(:title).map { |t| t.split(" ").first },
      "stemmed" => scoped.search("roasted").count,
      "prefix" => scoped.search("espr", prefix: true).count,
      "updated" => scoped.search("espresso").count,
      "chained" => scoped.search("coffee").limit(1).count,
      "with_scope" => scoped.published.search("coffee").count,
      "safe" => scoped.search("\"unbalanced ( AND").count,
      "empty" => scoped.search("   ").count
    }
  end

  def self.validator
    good = { "code" => "AB-12", "n" => 5, "site" => "https://example.com/x", "id" => "123e4567-e89b-12d3-a456-426614174000",
             "day" => "2026-12-22", "pin" => "1234", "terms" => "yes", "a" => "same", "b" => "same", "sku" => "SKU-1",
             "kind" => "book", "score" => "7.5", "flag" => "true", "word" => "abc" }
    bad = { "code" => "AB 12!", "n" => 50, "site" => "ftp:/nope", "id" => "123", "day" => "yesterday", "pin" => "12a4",
            "terms" => "no", "a" => "x", "b" => "y", "sku" => "X-1", "kind" => "banned", "score" => "seven", "flag" => "maybe",
            "word" => "abcdef" }
    rules = { "code" => "required|alpha_dash|regex:/\\A[A-Z]{2}-\\d+\\z/", "n" => "integer|between:1,10", "site" => "url",
              "id" => "uuid", "day" => "date", "pin" => "digits:4", "terms" => "accepted", "a" => "same:b",
              "b" => "different:sku", "sku" => "starts_with:SKU-", "kind" => "not_in:banned,spam", "score" => "numeric|max:10",
              "flag" => "boolean", "word" => "size:3" }
    symbol_keys = Rusp::Validator.check({ title: "" }, title: "required")
    { "good" => Rusp::Validator.check(good, rules).to_h, "bad" => Rusp::Validator.check(bad, rules).to_h,
      "bad_count" => Rusp::Validator.check(bad, rules).attribute_names.size,
      "symbol_keys" => symbol_keys.to_h, "valid?" => Rusp::Validator.valid?(good, rules),
      "raises" => (begin; Rusp::Validator.validate!(bad, rules); "no"; rescue Rusp::ValidationFailed => e; e.errors.size; end) }
  end
end
