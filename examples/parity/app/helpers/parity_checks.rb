# Data-layer parity scenarios: each is ordinary model code as an app
# developer writes it, returning what it observed. GET /checks/:name renders one as
# JSON; test/active_record_parity_test.rb asserts on the values.
module ParityChecks
  NAMES = %w[querying finders calculations relation_extras persistence bulk record_api attributes secure enums
             associations collections singular nested sti delegated scopes default_scope callbacks validations
             errors_api transactions locking dependents strict_readonly schema exceptions json sites mixed_timestamps time_strings]

  def self.run(name)
    case name
    when "querying" then querying
    when "finders" then finders
    when "calculations" then calculations
    when "relation_extras" then relation_extras
    when "persistence" then persistence
    when "bulk" then bulk
    when "record_api" then record_api
    when "mixed_timestamps" then mixed_timestamps
    when "time_strings" then time_strings
    when "attributes" then attributes
    when "secure" then secure
    when "enums" then enums
    when "associations" then associations
    when "collections" then collections
    when "singular" then singular
    when "nested" then nested
    when "sti" then sti
    when "delegated" then delegated
    when "scopes" then scopes
    when "default_scope" then default_scope
    when "callbacks" then callbacks
    when "validations" then validations
    when "errors_api" then errors_api
    when "transactions" then transactions
    when "locking" then locking
    when "dependents" then dependents
    when "strict_readonly" then strict_readonly
    when "schema" then schema
    when "exceptions" then exceptions
    when "json" then json
    when "sites" then sites
    else { "error" => "unknown check #{name}" }
    end
  end

  def self.uid
    (Time.now.to_f * 1_000_000).to_i.to_s(36) + rand(1_000_000).to_s(36)
  end

  def self.author(name = nil)
    Author.create!(name: name || "Author #{uid}")
  end

  def self.post(author, title, **attrs)
    author.posts.create!(title: title, **attrs)
  end

  # where with ranges, arrays, nil, associations and joined tables; not,
  # missing, associated, or, and, merge, excluding, invert_where.
  def self.querying
    u = uid
    a = author("Q #{u}")
    b = Author.create!(name: "R #{u}", email: "  X#{u}@MAIL.TEST ")
    p1 = post(a, "one #{u}", views: 5, published: true)
    p2 = post(a, "two #{u}", views: 15)
    p3 = post(b, "three #{u}", views: 25, published: true)
    p3.comments.create!(body: "hi")
    mine = Post.where(author: [a, b])
    {
      "range" => mine.where(views: 10..30).order(:id).pluck(:title).map { |t| t.split.first },
      "endless" => mine.where(views: 20..).count,
      "array" => mine.where(id: [p1.id, p3.id]).count,
      "nil" => mine.where(published_at: nil).count,
      "assoc" => Post.where(author: a).count,
      "assoc_id" => Post.where(author_id: b.id).count,
      "joined_hash" => Author.joins(:posts).where(posts: { published: true }).where(id: [a.id, b.id]).distinct.count,
      "not_nand" => mine.where.not(views: 5, published: true).count,
      "not_nil" => mine.where.not(published_at: nil).count,
      "missing" => Post.where.missing(:comments).where(author: [a, b]).count,
      "associated" => Post.where.associated(:comments).where(author: [a, b]).pluck(:id) == [p3.id],
      "or" => mine.where(views: 5).or(mine.where(views: 25)).count,
      "and" => mine.where(published: true).and(Post.where(views: 25)).count,
      "merge" => mine.merge(Post.published).count,
      "excluding" => mine.excluding(p1, p2).pluck(:id) == [p3.id],
      "without" => mine.without(p1).count,
      "invert_where" => mine.where(views: 5).invert_where.where(author: [a, b]).count,
      "named_binds" => Post.where("views > :min AND author_id IN (:ids)", min: 10, ids: [a.id, b.id]).count,
      "array_cond" => Post.where(["views < ? AND author_id = ?", 10, a.id]).count,
      "alias_where" => Post.where(headline: "two #{u}").count,
      "normalized" => b.email == "x#{u}@mail.test", "normalized_find" => Author.find_by(email: " X#{u}@Mail.Test ") == b,
      "in_order_of" => mine.in_order_of(:views, [25, 5, 15]).pluck(:views),
      "to_sql" => Post.where(views: 3).order(:id).limit(2).to_sql,
      "annotate" => Post.where(views: 3).annotate("from parity").to_sql.include?("/* from parity */"),
      "limit_string" => [mine.order(:id).limit("2").pluck(:views), mine.order(:id).limit(2).offset("1").pluck(:views)],
      "sanitize_like" => Post.sanitize_sql_like("100%_off\\"),
      "sanitize_like_escape" => Post.sanitize_sql_like("a!b%c", "!"),
      "sanitize_like_found" => Post.where("title LIKE ? ESCAPE '\\'", "%" + Post.sanitize_sql_like("two #{u}") + "%").count,
      "sanitize_array" => Post.sanitize_sql_array(["title = ? AND views IN (?)", "it's", [1, 2]]),
      "sanitize_named" => Post.sanitize_sql_array(["views > :min", { min: 3 }]),
      "sanitize_conditions" => [Post.sanitize_sql_for_conditions(["views = ?", 5]), Post.sanitize_sql("views = 1"), Post.sanitize_sql(nil)],
      "preventing_writes" => begin
                               Post.while_preventing_writes { Post.create!(title: "never #{u}", views: 1, author: a) }
                               "wrote"
                             rescue ActiveRecord::ReadOnlyError
                               "refused"
                             end,
      "preventing_reads" => Post.while_preventing_writes { Post.where(views: 3).count } >= 0,
      "preventing_after" => Post.preventing_writes?,
      "compact_blank" => [["a", "", nil, " ", "b"].compact_blank, { "x" => "", "y" => "1", "z" => nil }.compact_blank]
    }
  end

  # sole, find_sole_by, second..fifth, first(n), last(n), take(n), find(*ids)
  def self.finders
    u = uid
    a = author("F #{u}")
    ps = (1..6).map { |i| post(a, "p#{i} #{u}", views: i) }
    rel = Post.where(author: a).order(:views)
    sole_err = begin; rel.sole; "none"; rescue ActiveRecord::SoleRecordExceeded => e; e.class.name; end
    missing = begin; Post.where(author: a, views: 99).sole; "none"; rescue ActiveRecord::RecordNotFound => e; e.class.name; end
    found = Post.find(ps[1].id, ps[0].id)
    {
      "second" => rel.second.views, "third" => rel.third.views, "fourth" => rel.fourth.views, "fifth" => rel.fifth.views,
      "second_to_last" => rel.second_to_last.views,
      "first_n" => rel.first(2).map(&:views), "last_n" => rel.last(2).map(&:views), "take_n" => rel.take(3).size,
      "find_many" => found.map(&:views), "find_array" => Post.find([ps[2].id]).map(&:views),
      "sole" => Post.where(author: a, views: 3).sole.views,
      "find_sole_by" => Post.find_sole_by(author_id: a.id, views: 4).views,
      "sole_many" => sole_err, "sole_none" => missing,
      "find_by_string" => Post.find_by("views = ? AND author_id = ?", 5, a.id).views,
      "find_by!" => (begin; Post.find_by!(title: "nope #{u}"); "found"; rescue ActiveRecord::RecordNotFound; "not found"; end),
      "find_slug" => Post.find("#{ps[0].id}-slug").id == ps[0].id,
      "exists_hash" => Post.exists?(title: "p1 #{u}"), "exists_array" => Post.exists?(["views > ? AND author_id = ?", 5, a.id]),
      "exists_id" => Post.exists?(ps[0].id), "exists_false" => Post.exists?(false)
    }
  end

  def self.calculations
    u = uid
    a = author("C #{u}")
    post(a, "c1 #{u}", views: 10, status: :live)
    post(a, "c2 #{u}", views: 20, status: :live)
    post(a, "c3 #{u}", views: 20, status: :review)
    rel = Post.where(author: a)
    grouped = rel.group(:status).count
    {
      "count_col" => rel.count(:views), "count_distinct" => rel.distinct.count(:views),
      "calculate_sum" => rel.calculate(:sum, :views), "calculate_max" => rel.calculate(:maximum, :views),
      "average" => rel.average(:views).round(2),
      "group_count" => grouped, "group_sum" => rel.group(:views).sum(:views),
      "having" => rel.group(:views).having("COUNT(*) > ?", 1).count,
      "group_order" => rel.group(:status).order("count_all DESC").count.keys.first,
      "pluck_multi" => rel.order(:id).pluck(:views, :status),
      "pick" => rel.order(:id).pick(:title),
      "select_alias" => rel.select("posts.*, views * 2 AS double_views").order(:id).first.double_views,
      "ids" => rel.ids.size
    }
  end

  # with (CTE), from, unscope, only, reselect, regroup, none, create_with, explain
  def self.relation_extras
    u = uid
    a = author("X #{u}")
    post(a, "x1 #{u}", views: 1)
    post(a, "x2 #{u}", views: 50)
    rel = Post.where(author: a)
    cte = Post.with(popular: Post.where("views > 10")).from("popular AS posts").where(author_id: a.id).count
    made = Author.create_with(email: "cw#{u}@mail.test").find_or_create_by(name: "CW #{u}")
    again = Author.create_with(email: "other@mail.test").find_or_create_by(name: "CW #{u}")
    {
      "cte" => cte,
      "from_subquery" => Post.from(rel.where("views > 10"), :posts).count,
      "unscope_order" => rel.order(:views).unscope(:order).to_sql.include?("ORDER"),
      "unscope_where_col" => rel.where(views: 1).unscope(where: :views).count,
      "only" => rel.order(:id).limit(1).only(:where).count,
      "reselect" => rel.select(:id).reselect(:title).to_sql.include?("\"title\""),
      "regroup" => rel.group(:views).regroup(:author_id).count.size,
      "none" => rel.none.to_a.size, "none_count" => Post.none.count,
      "create_with" => made.email, "create_with_found" => again.email,
      "explain" => rel.explain.include?("QUERY PLAN"),
      "distinct" => Author.joins(:posts).where(id: a.id).distinct.count,
      "readonly" => rel.readonly.first.readonly?,
      "lock" => rel.lock.count
    }
  end

  def self.persistence
    u = uid
    a = author("P #{u}")
    p = post(a, "per #{u}")
    Post.update(p.id, body: "via update")
    upd = Post.find(p.id).body
    n = Post.where(author: a).update_all(views: 7)
    s = Post.where(author: a).update_all(["views = views + ?", 3])
    p2 = post(a, "per2 #{u}")
    deleted = Post.delete_by(id: p2.id)
    p3 = post(a, "per3 #{u}")
    destroyed = Post.destroy_by(id: p3.id).size
    Post.where(author: a).touch_all
    p.reload
    before = p.views
    p.increment!(:views, 2, touch: true)
    p.decrement!(:views)
    d = p.dup
    c = p.clone
    gone = post(a, "gone #{u}")
    gone.destroy
    {
      "update" => upd, "update_all" => n, "update_all_sql" => s, "delete_by" => deleted, "destroy_by" => destroyed,
      "views" => [before, p.views, Post.find(p.id).views],
      "dup_new" => d.new_record?, "dup_id" => d.id.nil?, "dup_title" => d.title,
      "clone_same" => c.id == p.id && c.persisted?,
      "destroyed" => gone.destroyed?, "frozen" => gone.frozen?,
      "frozen_write" => (begin; gone.title = "x"; "no"; rescue FrozenError; "FrozenError"; end),
      "previously_new" => Post.create!(author: a, title: "pn #{u}").previously_new_record?,
      "persisted" => p.persisted?, "new_record" => Post.new.new_record?,
      "update_bang" => (begin; p.update!(title: ""); "saved"; rescue ActiveRecord::RecordInvalid => e; e.record.errors.full_messages; end)
    }
  end

  def self.bulk
    u = uid
    r1 = Tag.insert_all([{ name: "a#{u}" }, { name: "b#{u}" }])
    r2 = Tag.upsert_all([{ id: r1.rows[0][0], name: "a2#{u}" }], unique_by: :id)
    r3 = Tag.insert({ name: "c#{u}" }, returning: [:id, :name])
    dup = begin
      Author.insert_all!([{ name: "Dup #{u}", email: "dup#{u}@mail.test" }, { name: "Dup2 #{u}", email: "dup#{u}@mail.test" }])
      "inserted"
    rescue ActiveRecord::RecordNotUnique => e
      e.class.name
    end
    {
      "insert_all" => r1.length, "upserted" => Tag.find(r1.rows[0][0]).name == "a2#{u}", "upsert_rows" => r2.length,
      "returning" => r3.first["name"], "timestamps" => !Tag.find(r1.rows[1][0]).created_at.nil?,
      "insert_all!" => dup
    }
  end

  # Rows stored to the second (older data) next to rows with fractions
  # (another program's, and today's): they read, order and compare together.
  def self.mixed_timestamps
    u = uid
    a = author("Mixed #{u}")
    old = post(a, "old #{u}")
    frac = post(a, "frac #{u}")
    fresh = post(a, "fresh #{u}")
    ids = [old.id, frac.id, fresh.id]
    Post.where(id: old.id).update_all(updated_at: "2026-01-01 10:00:00")
    Post.where(id: frac.id).update_all(updated_at: "2026-01-01 10:00:00.250000")
    o = Post.find(old.id)
    r = Post.find(frac.id)
    versions = [o.cache_version.to_s, r.cache_version.to_s, Post.find(fresh.id).cache_version.to_s.length]
    order = Post.where(id: ids).order(:updated_at).pluck(:id) == ids
    newer = Post.where(id: ids).where("updated_at > ?", "2026-01-01 10:00:00").order(:id).pluck(:id) == [frac.id, fresh.id]
    o.update!(views: 9)
    resaved = Post.find(old.id).cache_version.to_s > r.cache_version.to_s && Post.where(id: ids).order(updated_at: :desc).first.id == old.id
    { "versions" => versions, "order" => order, "newer" => newer, "resaved" => resaved }
  end

  # A datetime keeps its microseconds as stored, reads to the second, and
  # goes out as ISO 8601 with milliseconds in JSON (every JSON path).
  def self.time_strings
    u = uid
    a = author("Times #{u}")
    p = post(a, "times #{u}")
    raw = p.created_at_before_type_cast.to_s
    ms = (raw[20, 3].to_s + "000")[0, 3].to_s
    iso = raw[0, 10] + "T" + raw[11, 8] + "." + ms + "Z"
    fresh = Post.find(p.id)
    streamed = Post.where(id: p.id).to_json_with(only: [:id, :created_at])
    Post.where(id: p.id).update_all(created_at: "2026-01-01 10:00:00")
    old = Post.find(p.id)
    {
      "stored" => raw.length > 20 && raw[19] == ".",
      "reader" => [p.created_at.to_s.length, fresh.created_at.to_s == raw[0, 19], fresh.read_attribute(:created_at).to_s == raw[0, 19]],
      "to_fs" => [fresh.created_at.to_fs(:db) == raw[0, 19], fresh.created_at.to_fs(:iso8601) == raw[0, 10] + "T" + raw[11, 8] + "Z"],
      "json" => [fresh.to_json_with(only: [:created_at]) == "{\"created_at\":\"#{iso}\"}", fresh.as_json["created_at"] == iso,
                 streamed == "[{\"id\":#{p.id},\"created_at\":\"#{iso}\"}]"],
      "seconds_row" => [old.created_at.to_s, old.to_json_with(only: [:created_at])],
      "precision" => [Rusp::TableInfo.usec_type?("datetime(6)"), Rusp::TableInfo.usec_type?("datetime"), Rusp::TableInfo.usec_type?("DATETIME(0)")]
    }
  end

  def self.record_api
    u = uid
    a = author("Api #{u}")
    p = post(a, "api #{u}", views: 3)
    other = Post.find(p.id)
    p.title = "changed #{u}"
    # two saves in the same second: each moves cache_version, as stored
    again = Post.find(p.id)
    v1 = again.cache_version.to_s
    again.update!(views: 4)
    v2 = again.cache_version.to_s
    again.update!(views: 5)
    versions = [v1 != v2, v2 != again.cache_version.to_s, Post.find(p.id).cache_version.to_s == again.cache_version.to_s]
    {
      "attributes" => p.attributes.key?("title"), "slice" => p.slice(:id, :views), "values_at" => p.values_at(:views, :status),
      "has_attribute" => [p.has_attribute?(:title), p.has_attribute?(:nope)],
      "attribute_present" => p.attribute_present?(:body),
      "before_type_cast" => (p.views = "12abc"; [p.views_before_type_cast, p.read_attribute_before_type_cast(:views)]),
      "cache_key" => other.cache_key == "posts/#{p.id}",
      "cache_version" => other.cache_version.to_s.length == 20,
      "versions_within_a_second" => versions,
      "cache_key_with_version" => other.cache_key_with_version.start_with?("posts/#{p.id}-"),
      "to_param" => [other.to_param, Post.new.to_param], "to_key" => [other.to_key, Post.new.to_key],
      "equal" => other == Post.find(p.id), "eql_hash" => [other].include?(Post.find(p.id)) && other.hash == Post.find(p.id).hash,
      "new_not_equal" => Post.new == Post.new,
      "changed" => p.changed, "title_was" => p.title_was == "api #{u}",
      "changed_from_to" => p.title_changed?(from: "api #{u}", to: "changed #{u}"),
      "model_name" => [Post.model_name.human, Post.model_name.param_key, Post.model_name.route_key],
      "human_attribute" => Post.human_attribute_name(:author_id),
      "column_names" => Post.column_names.include?("lock_version"),
      "columns_hash" => Post.columns_hash["title"].type.to_s,
      "becomes" => Car.create!(name: "B #{u}").becomes(Vehicle).class.name
    }
  end

  def self.attributes
    u = uid
    acc = Account.new(email: "Attr#{u}@mail.test", password: "secret123", terms: "1", nickname: "  Big   NICK ")
    acc.price_cents = "$12.50"
    acc.preferences = { "color" => "blue", "n" => 2 }
    acc.theme = "dark"
    acc.ssn = "123-45-6789"
    acc.save!
    back = Account.find(acc.id)
    back.preferences["color"] = "red"
    inplace = back.changed?
    back.save!
    raw = Account.connection.select_value("SELECT ssn FROM accounts WHERE id = ?", nil, [acc.id])
    {
      "custom_type" => back.price_cents, "default" => Account.new.plan, "virtual_default" => [Account.new.remember_me, Account.new.signup_source],
      "serialize" => Account.find(acc.id).preferences, "inplace_change" => inplace,
      "store" => [back.theme, Account.find(acc.id).settings], "store_changed" => (back.theme = "light"; back.theme_changed?),
      "normalizes" => back.nickname, "normalize_value_for" => Account.normalize_value_for(:nickname, "  A  B "),
      "encrypted_at_rest" => raw.to_s.start_with?("rusp1:") && !raw.to_s.include?("6789"),
      "decrypted" => back.ssn, "deterministic_query" => Account.where(ssn: "123-45-6789").exists?,
      "encrypted_attribute" => back.encrypted_attribute?(:ssn),
      "attribute_names" => Account.attribute_names.include?("remember_me")
    }
  end

  def self.secure
    u = uid
    acc = Account.create!(email: "sec#{u}@mail.test", password: "pw-#{u}", password_confirmation: "pw-#{u}", terms: "1")
    bad_conf = Account.new(email: "x#{u}@mail.test", password: "a", password_confirmation: "b", terms: "1")
    bad_conf.valid?
    no_pw = Account.new(email: "y#{u}@mail.test", terms: "1")
    no_pw.valid?
    token = acc.auth_token
    acc.regenerate_auth_token
    reset = acc.password_reset_token
    conf = acc.generate_token_for(:email_confirmation)
    sid = acc.signed_id(purpose: :login, expires_in: 60)
    {
      "authenticate" => acc.authenticate("pw-#{u}") == acc, "wrong" => acc.authenticate("nope"),
      "authenticate_password" => acc.authenticate_password("pw-#{u}") == acc,
      "confirmation_error" => bad_conf.errors[:password_confirmation], "blank_error" => no_pw.errors[:password],
      "token_length" => token.to_s.length, "regenerated" => acc.auth_token != token && Account.find(acc.id).auth_token == acc.auth_token,
      "reset_found" => Account.find_by_password_reset_token(reset) == acc,
      "token_for" => Account.find_by_token_for(:email_confirmation, conf) == acc,
      "token_for_bad" => Account.find_by_token_for(:email_confirmation, conf + "x").nil?,
      "token_for_changed" => (acc.update!(email: "changed#{u}@mail.test"); Account.find_by_token_for(:email_confirmation, conf).nil?),
      "signed_id" => Account.find_signed(sid, purpose: :login) == acc,
      "signed_wrong_purpose" => Account.find_signed(sid).nil?,
      "find_signed!" => (begin; Account.find_signed!("junk"); "found"; rescue ActiveSupport::MessageVerifier::InvalidSignature; "invalid"; end)
    }
  end

  # to_json(include: ...) of relations: what each record's own JSON says,
  # whichever way the relation writes it (Rusp streams most of these
  # straight off the query; the rest go through the records).
  def self.json
    u = uid
    a = author("J #{u}")
    b = author("K \"#{u}\" <&>")
    p1 = post(a, "j1 #{u}", body: "line\nbreak \u00e9 \"q\"", views: 3, published: true)
    p1.status_live!
    post(b, "j2 #{u}")
    p3 = post(b, "j3 #{u}", body: nil)
    p1.comments.create!(body: "c1")
    mine = Post.where(id: [p1.id, p3.id]).or(Post.where(author: [a, b]))
    {
      "joined" => json_same(mine.includes(:author).order(:id), nil, nil, { author: { only: [:id, :name] } }),
      "joined_all" => json_same(mine.includes(:author).order(id: :desc), nil, nil, :author),
      "joined_except" => json_same(mine.includes(:author).order(:id).limit(2), nil, [:body], { author: { except: [:email] } }),
      "plain" => json_same(mine.order(:id), [:id, :title, :status, :published, :published_at], nil, nil),
      "plain_all" => json_same(mine.order(:id).offset(1), nil, nil, nil),
      "has_many" => json_same(mine.includes(:author, :comments).order(:id), nil, nil, [:author, :comments]),
      "not_included" => json_same(mine.order(:id), nil, nil, { author: { only: [:name] } }),
      "selected" => json_same(mine.includes(:author).select(:id, :title).order(:id), nil, nil, :author),
      "owner" => json_same(a.posts.includes(:author), [:id], nil, { author: { only: [:name] } }),
      "comments" => json_same(Comment.where(post_id: p1.id).includes(:post), nil, nil, { post: { only: [:title, :status] } }),
      "none" => json_same(mine.none, nil, nil, nil),
      "script_safe" => json_script_safe(author("S </script> #{u}")),
      "queries" => json_queries(mine)
    }
  end

  # A model method that is a fixed chain on an association (a relation
  # site: built once per worker, copied for each owner) answers what the
  # chain written out answers, for every owner and argument.
  def self.sites
    u = uid
    t1 = Tag.create!(name: "s1 #{u}")
    t2 = Tag.create!(name: "s2 #{u}")
    p = post(author, "site #{u}")
    3.times { Tagging.create!(tag: t1, taggable: p) }
    Tagging.create!(tag: t2, taggable: p)
    {
      "t1" => [t1.newest_taggings.to_a.map { |x| x.id }, site_plain(t1, 2)],
      "t2" => [t2.newest_taggings.to_a.map { |x| x.id }, site_plain(t2, 2)],
      "t1_again" => [t1.newest_taggings.to_a.map { |x| x.id }, site_plain(t1, 2)],
      "n3" => [t1.newest_taggings(3).to_a.map { |x| x.id }, site_plain(t1, 3)],
      "json" => [t2.newest_taggings.to_json_with(only: [:id, :tag_id]), JSON.generate(Tagging.where(tag_id: t2.id).order(id: :desc).limit(2).to_a.map { |x| { "id" => x.id, "tag_id" => x.tag_id } })],
      "json_t1" => [t1.newest_taggings.to_json_with(only: [:id]), JSON.generate(Tagging.where(tag_id: t1.id).order(id: :desc).limit(2).to_a.map { |x| { "id" => x.id } })],
      "new_owner" => Tag.new(name: "n #{u}").newest_taggings.to_a.size,
      "build" => t2.newest_taggings.new.tag_id == t2.id,
      # (a scoping block: the site is bypassed, the chain runs as written)
      "unscoped" => Tagging.unscoped { [t2.newest_taggings.to_a.size, t2.taggings.order(id: :desc).limit(2).to_a.size] }
    }
  end

  def self.site_plain(t, n)
    Tagging.where(tag_id: t.id).order(id: :desc).limit(n).to_a.map { |x| x.id }
  end

  # The relation's JSON against its records' own, joined: the row count
  # when they agree.
  def self.json_same(rel, only, except, include)
    whole = rel.to_json_with(only: only, except: except, include: include)
    each = "[" + rel.to_a.map { |r| r.to_json_with(only: only, except: except, include: include) }.join(",") + "]"
    whole == each ? JSON.parse(whole).size : "#{whole} != #{each}"
  end

  # Streamed JSON escapes for <script> as JSON.generate does: no raw < > &
  # or U+2028/2029 (a JSON island in a page must not end the script).
  def self.json_script_safe(a)
    p = post(a, "</script><b>&\u2028\u2029", body: "x</SCRIPT>")
    rel = Post.where(id: p.id).includes(:author)
    whole = rel.to_json_with(only: [:id, :title, :body], include: { author: { only: [:name] } })
    { "same" => whole == "[" + rel.to_a.map { |r| r.to_json_with(only: [:id, :title, :body], include: { author: { only: [:name] } }) }.join(",") + "]",
      "raw" => whole.include?("<") || whole.include?(">") || whole.include?("&") || whole.include?("\u2028") || whole.include?("\u2029"),
      "escaped" => whole.include?("\\u003c/script\\u003e\\u003cb\\u003e\\u0026\\u2028\\u2029"),
      "title" => JSON.parse(whole)[0]["title"].to_s == "</script><b>&\u2028\u2029" }
  end

  def self.json_queries(mine)
    q0 = Rusp::DB.query_count
    mine.includes(:author).order(:id).to_json_with(include: :author)
    Rusp::DB.query_count - q0
  end

  def self.enums
    u = uid
    a = author("E #{u}")
    p = post(a, "e #{u}")
    acc = Account.new(email: "enum#{u}@mail.test", password: "x", terms: "1", terms_version: "v9")
    acc.valid?
    {
      "default" => p.status, "prefix_predicate" => p.status_draft?, "bang" => (p.status_live!; Post.find(p.id).status),
      "prefix_scope" => Post.status_live.where(author: a).count, "not_scope" => Post.not_status_live.where(author: a).count,
      "mapping" => Post.statuses, "suffix" => Account.new.member_role?,
      "string_enum" => Account.terms_versions, "validate" => acc.errors[:terms_version],
      "where_label" => Post.where(status: :live, author_id: a.id).count,
      "invalid" => (begin; Post.new(status: :bogus); "ok"; rescue ArgumentError => e; e.message; end)
    }
  end

  def self.associations
    u = uid
    a = author("As #{u}")
    p1 = post(a, "as1 #{u}", published: true)
    post(a, "as2 #{u}")
    c = p1.comments.create!(body: "first")
    Profile.create!(author: a, bio: "bio").create_avatar!(url: "pic.png")
    t = Tag.create!(name: "t#{u}")
    p1.tags << t
    q0 = Rusp::DB.query_count
    inverse_same = p1.comments.to_a.first.post.equal?(p1)
    inverse_queries = Rusp::DB.query_count - q0
    {
      "scoped_has_many" => a.published_posts.count, "ordered" => a.posts.map(&:title).first == "as1 #{u}",
      "through" => a.comments.count, "has_one_through" => a.avatar.url,
      "source_type" => t.posts.to_a.map(&:id) == [p1.id], "polymorphic" => Tagging.where(taggable: p1).count,
      "inverse_of" => inverse_same, "inverse_queries" => inverse_queries,
      "has_one_scope" => p1.latest_comment.id == c.id,
      "counter_cache" => Author.find(a.id).posts_count, "comments_count" => Post.find(p1.id).comments_count,
      "type_mismatch" => (begin; c.post = a; "assigned"; rescue ActiveRecord::AssociationTypeMismatch => e; e.class.name; end),
      "required" => (b = Comment.new(body: "orphan"); b.valid?; b.errors[:post]),
      "reflect" => Post.reflect_on_association(:comments).macro.to_s
    }
  end

  def self.collections
    u = uid
    a = author("Co #{u}")
    p = post(a, "co #{u}")
    c1 = p.comments.build(body: "built")
    size_before = p.comments.size
    p.save!
    c2 = p.comments.create!(body: "created")
    c3 = Comment.new(body: "pushed")
    p.comments << c3
    ids = p.comment_ids
    found = p.comments.find(c2.id).body
    p.comments.delete(c3)
    nullified = !Comment.exists?(c3.id)
    p.comments.destroy(c2)
    t1 = Tag.create!(name: "c1#{u}")
    t2 = Tag.create!(name: "c2#{u}")
    p.tag_ids = [t1.id, t2.id]
    tags_after = p.tags.count
    p.tags = [t2]
    replaced = p.tags.pluck(:name)
    p.tags.clear
    {
      "built_size" => size_before, "built_saved" => c1.persisted?, "ids" => ids.size, "find" => found,
      "delete_uses_dependent" => nullified, "destroy" => !Comment.exists?(c2.id),
      "ids_writer" => tags_after, "replace" => replaced, "clear" => p.tags.count,
      "exists" => p.comments.exists?, "any" => p.comments.any?, "empty" => p.tags.empty?, "length" => p.comments.length,
      "include" => p.comments.include?(c1), "reload" => p.comments.reload.size,
      "new_owner" => (np = Post.new(title: "np #{u}", author: a); np.comments.build(body: "x"); np.comments.size)
    }
  end

  def self.singular
    u = uid
    a = author("S #{u}")
    prof = a.build_profile(bio: "built")
    built_new = prof.new_record?
    a.save!
    p = Post.new(title: "s #{u}")
    au = p.build_author(name: "Built author #{u}")
    p.save!
    p2 = post(a, "s2 #{u}")
    p2.author = au
    changed = p2.author_changed?
    p2.save!
    {
      "build_has_one" => built_new, "saved_with_owner" => prof.persisted? && Profile.find(prof.id).author_id == a.id,
      "build_belongs_to" => au.persisted? && p.author_id == au.id,
      "create_assoc" => a.create_profile!(bio: "second").bio, "old_nullified" => Profile.where(author_id: a.id).count,
      "changed" => changed, "previously_changed" => p2.author_previously_changed?,
      "reload" => p2.reload_author.name == au.name, "reset" => p2.reset_author.nil?
    }
  end

  def self.nested
    u = uid
    a = author("N #{u}")
    p = Post.create!(author: a, title: "nested #{u}",
                     comments_attributes: [{ body: "one" }, { body: "two" }, { body: "" }])
    created = p.comments.count
    first = p.comments.first
    p.update!(comments_attributes: [{ id: first.id, body: "edited" }, { id: p.comments.last.id, _destroy: "1" }])
    bad = Post.new(author: a, title: "bad #{u}", comments_attributes: [{ body: "spam" }])
    bad_valid = bad.valid?
    too_many = begin
      Post.new(author: a, title: "many", comments_attributes: (1..6).map { |i| { body: "c#{i}" } })
      "accepted"
    rescue ActiveRecord::NestedAttributes::TooManyRecords => e
      e.class.name
    end
    {
      "created" => created, "edited" => Comment.find(first.id).body, "destroyed" => p.comments.count,
      "invalid_child" => bad_valid, "child_errors" => bad.errors.full_messages,
      "limit" => too_many, "form_hash" => Post.new(comments_attributes: { "0" => { "body" => "a" }, "1" => { "body" => "b" } }).comments.size
    }
  end

  def self.sti
    u = uid
    car = Car.create!(name: "car #{u}")
    truck = Truck.create!(name: "truck #{u}", wheels: 6)
    mine = Vehicle.where(name: ["car #{u}", "truck #{u}"])
    {
      "type" => car.type, "base_finds_subclass" => Vehicle.find(car.id).class.name,
      "kinds" => mine.order(:id).map(&:kind), "subclass_scope" => Car.where(name: ["car #{u}", "truck #{u}"]).count,
      "sti_name" => Truck.sti_name, "base_class" => Truck.base_class.name, "table" => Truck.table_name,
      "becomes" => truck.becomes(Car).kind, "becomes!" => truck.becomes!(Car).type,
      "new_sets_type" => Truck.new.type, "descends" => Car.descends_from_active_record?
    }
  end

  def self.delegated
    u = uid
    e = Entry.create!(title: "e #{u}", entryable: Message.new(subject: "hello #{u}"))
    ph = Entry.create!(title: "p #{u}", entryable: Photo.new(url: "x.png"))
    {
      "class" => e.entryable_class.name, "name" => e.entryable_name, "predicate" => [e.message?, e.photo?],
      "accessor" => e.message.subject, "nil_other" => e.photo.nil?, "id" => e.message_id == e.entryable_id,
      "scope" => Entry.photos.where(id: [e.id, ph.id]).count, "types" => Entry.entryable_types
    }
  end

  def self.scopes
    u = uid
    a = author("Sc #{u}")
    post(a, "sc1 #{u}", views: 100, published: true)
    post(a, "sc2 #{u}", views: 1)
    mine = Post.where(author: a)
    inner = nil
    mine.scoping { inner = Post.count }
    {
      "chained" => mine.published.with_views_over(50).count, "class_method" => Author.where(id: a.id).alphabetical.count,
      "association_scope" => a.posts.published.count, "scoping" => inner,
      "unscoped_block" => Document.unscoped { Document.where(name: "none").to_sql.include?("archived") }
    }
  end

  def self.default_scope
    u = uid
    Document.create!(name: "live #{u}")
    Document.unscoped.create!(name: "old #{u}", archived: true)
    {
      "default" => Document.where(name: ["live #{u}", "old #{u}"]).count,
      "unscoped" => Document.unscoped.where(name: ["live #{u}", "old #{u}"]).count,
      "new_gets_scope" => Document.new.archived, "scope_chain" => Document.named("old #{u}").count,
      "unscope_where" => Document.unscope(where: :archived).where(name: "old #{u}").count
    }
  end

  def self.callbacks
    u = uid
    Post::LOG.clear
    a = author("Cb #{u}")
    p = nil
    Post.transaction do
      p = post(a, "  cb #{u}  ")
      Post::LOG << "inside"
    end
    created = Post::LOG.dup
    Post::LOG.clear
    p.update!(views: 3)
    untouched = Post::LOG.dup
    Post::LOG.clear
    p.update!(title: "cb2 #{u}")
    updated = Post::LOG.dup
    Post::LOG.clear
    p.destroy
    destroyed = Post::LOG.dup
    Account::INITS.clear
    Account.new
    acc = Account.create!(email: "cbk#{u}@mail.test", password: "x", terms: "1")
    Account::INITS.clear
    Account.find(acc.id)
    {
      "title_stripped" => p.title.start_with?("cb2"), "created" => created, "no_title_change" => untouched,
      "updated" => updated, "destroyed" => destroyed, "after_find_initialize" => Account::INITS
    }
  end

  def self.validations
    u = uid
    acc = Account.new(email: "bad", nickname: "ab", age: 7, plan: "legacy", starts_on: "2027-01-02", ends_on: "2027-01-01")
    acc.valid?
    dup = Account.create!(email: "val#{u}@mail.test", password: "x", terms: "1")
    other = Account.new(email: "val#{u}@mail.test", password: "x", terms: "1")
    other.valid?
    on_update = dup.valid?
    ex = Account.new(email: "who@example.invalid", password: "x", terms: "1", nickname: "admin", ends_on: "2200-01-01")
    ex.valid?
    au = Author.new(name: "A", email: "nope")
    au.valid?
    Author.create!(name: "Uniq #{u}", email: "Case#{u}@mail.test")
    au2 = Author.new(name: "Uniq2", email: "case#{u}@MAIL.test")
    au2.valid?
    strict = begin
      Product.new(name: "s #{u}", quantity: 0).valid?
      "valid"
    rescue ActiveModel::StrictValidationFailed => e
      e.message
    end
    {
      "messages" => acc.errors.to_h, "on_create_uniqueness" => other.errors[:email], "on_update_skips" => on_update,
      "custom" => ex.errors.full_messages, "each_validator" => au.errors[:email], "length_range" => au.errors[:name],
      "case_insensitive" => au2.errors[:email], "strict" => strict,
      "validators_on" => Post.validators_on(:title).map(&:kind).sort
    }
  end

  def self.errors_api
    p = Post.new
    p.valid?
    p.errors.add(:title, :too_short, count: 3)
    p.errors.add(:base, "Something is off")
    entry = p.errors.where(:title, :too_short).first
    out = []
    p.errors.each { |e| out << [e.attribute.to_s, e.type.to_s] }
    {
      "full_messages" => p.errors.full_messages, "details" => p.errors.details[:title],
      "of_kind" => [p.errors.of_kind?(:title, :blank), p.errors.of_kind?(:title, :taken)],
      "added" => p.errors.added?(:title, :too_short, count: 3), "where" => entry.full_message,
      "each" => out.size, "messages_key" => p.errors.messages.key?(:title), "attribute_names" => p.errors.attribute_names.map(&:to_s),
      "count" => p.errors.count, "delete" => (p.errors.delete(:base); p.errors.full_messages_for(:base).size),
      "i18n" => (c = Comment.new(body: ""); c.valid?; c.errors.full_messages_for(:body))
    }
  end

  def self.transactions
    u = uid
    a = author("Tx #{u}")
    Post.transaction do
      post(a, "outer #{u}")
      Post.transaction do
        post(a, "joined #{u}")
        raise ActiveRecord::Rollback
      end
    end
    joined = Post.where(author: a).count
    Post.transaction do
      post(a, "outer2 #{u}")
      Post.transaction(requires_new: true) do
        post(a, "savepoint #{u}")
        raise ActiveRecord::Rollback
      end
    end
    after_savepoint = Post.where(author: a).pluck(:title).map { |t| t.split.first }.sort
    begin
      ActiveRecord::Base.transaction do
        post(a, "boom #{u}")
        raise "boom"
      end
    rescue RuntimeError
      nil
    end
    Post::LOG.clear
    p = Post.new(author: a, title: "rolled #{u}")
    Post.transaction do
      p.save!
      raise ActiveRecord::Rollback
    end
    {
      "joined_rollback_ignored" => joined, "savepoint" => after_savepoint,
      "exception" => Post.where(author: a, title: "boom #{u}").count,
      "rolled_back_new" => p.new_record?, "after_rollback" => Post::LOG.include?("rollback rolled #{u}"),
      "connection" => ActiveRecord::Base.connection.transaction_open?
    }
  end

  def self.locking
    u = uid
    a = author("L #{u}")
    p = post(a, "lock #{u}")
    first = Post.find(p.id)
    second = Post.find(p.id)
    first.update!(views: 1)
    stale = begin; second.update!(views: 2); "saved"; rescue ActiveRecord::StaleObjectError => e; e.class.name; end
    locked = nil
    first.with_lock { locked = first.lock_version }
    {
      "stale" => stale, "lock_version" => Post.find(p.id).lock_version, "with_lock" => locked, "lock!" => first.lock!.id == p.id
    }
  end

  def self.dependents
    u = uid
    s = Shelf.create!(name: "s #{u}")
    s.books.create!(title: "b #{u}")
    kept = s.destroy
    l = Locker.create!(name: "l #{u}")
    l.keys.create!(code: "k")
    raised = begin; l.destroy; "destroyed"; rescue ActiveRecord::DeleteRestrictionError => e; e.class.name; end
    a = author("D #{u}")
    p = post(a, "d #{u}")
    p.comments.create!(body: "c")
    a.create_profile!(bio: "x")
    a.destroy
    {
      "restrict_with_error" => kept, "restrict_errors" => s.errors.full_messages, "shelf_kept" => Shelf.exists?(s.id),
      "restrict_with_exception" => raised,
      "destroy_cascade" => [Post.exists?(p.id), Comment.where(post_id: p.id).count, Profile.where(author_id: a.id).count]
    }
  end

  def self.strict_readonly
    u = uid
    a = author("Sr #{u}")
    post(a, "sr #{u}")
    strict = Author.strict_loading.find(a.id)
    lazy = begin; strict.posts.to_a; "loaded"; rescue ActiveRecord::StrictLoadingViolationError => e; e.class.name; end
    eager = Author.strict_loading.includes(:posts).find(a.id).posts.size
    ro = Post.where(author: a).readonly.first
    ro_err = begin; ro.update(views: 9); "saved"; rescue ActiveRecord::ReadOnlyRecord => e; e.class.name; end
    pr = Product.create!(name: "orig #{u}", price: 2, quantity: 3)
    q0 = Rusp::DB.query_count
    pd = Product.create!(name: "defaults #{u}")
    create_queries = Rusp::DB.query_count - q0
    q1 = Rusp::DB.query_count
    Shelf.create!(name: "s #{u}")
    plain_create_queries = Rusp::DB.query_count - q1
    ro_attr = begin; pr.update(name: "new"); "saved"; rescue ActiveRecord::ReadonlyAttributeError => e; e.class.name; end
    {
      "strict_lazy" => lazy, "strict_eager" => eager, "readonly" => ro_err, "readonly!" => Post.new.readonly!.readonly?,
      "attr_readonly" => ro_attr, "generated_column" => Product.find(pr.id).total,
      # what create gives back without a find: the generated column, the
      # defaults, the id and the timestamps as stored
      "created_total" => pr.total, "created_defaults" => [pd.price, pd.quantity, pd.total],
      "created_id" => pd.id.to_i > pr.id.to_i, "created_stamps" => !pd.created_at.nil? && pd.created_at == Product.find(pd.id).created_at,
      "create_queries" => create_queries, "plain_create_queries" => plain_create_queries, "db_kind" => Rusp::DB.kind
    }
  end

  def self.schema
    conn = ActiveRecord::Base.connection
    {
      "tables" => conn.tables.include?("products"), "scratch_reverted" => conn.table_exists?("scratch_notes"),
      "check_constraint" => (begin; Product.create!(name: "neg", price: -1); "saved"; rescue ActiveRecord::CheckViolation => e; e.class.name; end),
      "change_table" => Author.column_names.include?("rank"), "legacy_default" => Tag.new.legacy_code,
      "result" => conn.exec_query("SELECT 1 AS one").rows
    }
  end

  def self.exceptions
    {
      "not_found" => (begin; Post.find(-1); "found"; rescue ActiveRecord::RecordNotFound => e; e.message; end),
      "invalid" => (begin; Author.create!(name: ""); "saved"; rescue ActiveRecord::RecordInvalid => e; e.record.class.name; end),
      "not_saved" => (begin; Car.create!(name: "refuse"); "saved"; rescue ActiveRecord::RecordNotSaved => e; e.class.name; end),
      "save_false" => Car.new(name: "refuse").save,
      "not_unique" => (begin; Tag.connection.execute("INSERT INTO accounts (email, created_at, updated_at) VALUES ('nu@x', '2026-01-01 00:00:00', '2026-01-01 00:00:00'), ('nu@x', '2026-01-01 00:00:00', '2026-01-01 00:00:00')"); "inserted"; rescue ActiveRecord::RecordNotUnique => e; e.class.name; end),
      "unknown_attribute" => (begin; Post.new(nope: 1); "assigned"; rescue ActiveRecord::UnknownAttributeError => e; e.message; end),
      "statement_invalid" => (begin; Post.where("nope = 1").to_a; "ran"; rescue ActiveRecord::StatementInvalid => e; e.class.name; end),
      "base_is_record" => ActiveRecord::Base == Rusp::Record
    }
  end
end
