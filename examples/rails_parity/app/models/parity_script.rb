# Everyday ActiveRecord usage, run unchanged by Rails 8.1 (`bin/rails
# db:seed`) and by Rusp (the compiled `bin/rails_parity db:seed`, `rusp
# db:seed`): each case prints its label, its result's inspect (or the
# error's class and message) and the SQL it ran. test/rails_parity_test.rb
# compares the output with Rails' (test/fixtures/rails_parity/rails.txt).
# ParitySql (app/models/parity_sql.rb) collects the SQL.
module ParityScript
  SQL = []

  def self.show(label)
    SQL.clear
    out = begin
      yield.to_s
    rescue StandardError => e
      e.class.name.to_s + ": " + e.message.to_s
    end
    puts "## " + label
    puts "=> " + out
    SQL.each { |q| puts "SQL: " + q }
  end

  def self.run
    ParitySql.subscribe(SQL)
    ann = Author.create!(name: "Ann")
    bob = Author.create!(name: "Bob")
    hello = Post.create!(author: ann, title: "Hello", body: "First", published: true, views: 5)
    rails = Post.create!(author: ann, title: "Rails", body: "Second", published: true, views: 20)
    Post.create!(author: bob, title: "Draft", published: false, views: 0)
    Post.create!(author: bob, title: "Ruby", body: "Fourth", published: true, views: 12)
    hello.comments.create!(body: "Nice", approved: true)
    hello.comments.create!(body: "Meh")
    rails.comments.create!(body: "Great", approved: true)
    finders
    chaining
    scopes
    calculations
    enumerable
    inspects
    writes(ann)
    associations
    errors
    more_queries(ann)
    transactions(ann)
    times(ann)
    schema(ann)
    notifications
  end

  def self.finders
    show("find") { Post.find(1).title.inspect }
    show("find missing") { Post.find(999).inspect }
    show("find ids") { Post.find([1, 2]).map { |p| p.title }.inspect }
    show("find_by") { Post.find_by(title: "Rails").views.inspect }
    show("find_by missing") { Post.find_by(title: "Nope").inspect }
    show("find_by! missing") { Post.find_by!(title: "Nope").inspect }
    show("where hash") { Post.where(published: true).count.inspect }
    show("where array") { Post.where(id: [1, 2]).pluck(:title).inspect }
    show("where range") { Post.where(views: 5..15).pluck(:title).inspect }
    show("where nil") { Post.where(body: nil).pluck(:title).inspect }
    show("where.not") { Post.where.not(published: true).pluck(:title).inspect }
    show("or") { Post.where(published: false).or(Post.where(views: 20)).pluck(:title).inspect }
    show("where string") { Post.where("views > ?", 10).pluck(:title).inspect }
    show("first") { Post.first.title.inspect }
    show("last") { Post.last.title.inspect }
    show("take") { Post.take.title.inspect }
    show("first(2)") { Post.first(2).map { |p| p.title }.inspect }
    show("last(2)") { Post.last(2).map { |p| p.title }.inspect }
    show("take(2)") { Post.take(2).map { |p| p.title }.inspect }
    show("find_each") do
      t = []
      Post.find_each(batch_size: 2) { |p| t << p.title }
      t.inspect
    end
    show("find_or_create_by found") { Post.find_or_create_by(title: "Rails").id.inspect }
    show("find_or_create_by new") { Author.find_or_create_by(name: "Cy").name.inspect }
  end

  def self.chaining
    show("order") { Post.order(:views).pluck(:title).inspect }
    show("order desc") { Post.order(views: :desc).pluck(:title).inspect }
    show("limit offset") { Post.order(:id).limit(2).offset(1).pluck(:title).inspect }
    show("select") { Post.select(:title).order(:id).first.attributes.inspect }
    show("pluck two") { Post.order(:id).pluck(:id, :title).inspect }
    show("pick") { Post.where(author_id: 2).order(:id).pick(:title).inspect }
    show("ids") { Post.where(published: true).ids.inspect }
    show("distinct") { Post.distinct.order(:author_id).pluck(:author_id).inspect }
    show("group count") { Post.group(:author_id).count.inspect }
    show("having") { Post.group(:author_id).having("SUM(views) > 20").count.inspect }
    show("joins") { Post.joins(:author).where(authors: { name: "Bob" }).order(:id).pluck(:title).inspect }
    show("includes") { Post.includes(:comments).order(:id).map { |p| p.comments.size }.inspect }
    show("preload") { Post.preload(:author).order(:id).map { |p| p.author.name }.inspect }
    show("eager_load") { Post.eager_load(:comments).order(:id).map { |p| p.comments.size }.inspect }
    show("left_joins") { Post.left_joins(:comments).group(:id).order(:id).count("comments.id").inspect }
    show("merge") { Post.where(author_id: 1).merge(Post.where(views: 20)).pluck(:title).inspect }
    show("none") { Post.none.to_a.inspect }
    show("unscope") { Post.where(published: true).unscope(:where).count.inspect }
    show("reorder") { Post.order(:views).reorder(:title).pluck(:title).inspect }
    show("rewhere") { Post.where(published: true).rewhere(published: false).pluck(:title).inspect }
  end

  def self.scopes
    show("scope") { Post.published.count.inspect }
    show("scope on relation") { Post.where(author_id: 1).published.count.inspect }
    show("scope with argument") { Post.all.popular(12).order(:id).pluck(:title).inspect }
    show("class method on relation") { Post.where(published: true).order(:id).titles.inspect }
  end

  def self.calculations
    show("count") { Post.count.inspect }
    show("count column") { Post.count(:body).inspect }
    show("sum") { Post.sum(:views).inspect }
    show("average") { Post.average(:views).inspect }
    show("minimum") { Post.minimum(:views).inspect }
    show("maximum") { Post.maximum(:views).inspect }
    show("exists?") { Post.exists?(title: "Ruby").inspect }
    show("exists? id") { Post.exists?(999).inspect }
    show("any?") { Post.where(views: 0).any?.inspect }
    show("many?") { Post.where(views: 0).many?.inspect }
    show("empty?") { Post.where(views: 1000).empty?.inspect }
    show("size not loaded") { Post.all.size.inspect }
    show("length") { Post.all.length.inspect }
    show("size loaded") do
      r = Post.all
      r.load
      SQL.clear
      r.size.inspect
    end
  end

  def self.enumerable
    show("each") do
      t = []
      Post.order(:id).each { |p| t << p.views }
      t.inspect
    end
    show("map") { Post.order(:id).map { |p| p.title }.inspect }
    show("select block") { Post.order(:id).select { |p| p.views > 10 }.map { |p| p.title }.inspect }
    show("[0]") { Post.order(:id)[0].title.inspect }
    show("[1..2]") { Post.order(:id)[1..2].map { |p| p.title }.inspect }
    show("to_a") { Post.all.to_a.size.inspect }
    show("group_by") { Post.order(:id).group_by { |p| p.author_id }.transform_values { |l| l.size }.inspect }
    show("index_by") { Post.order(:id).index_by { |p| p.title }.keys.inspect }
    show("sum block") { Post.all.sum { |p| p.views }.inspect }
  end

  def self.inspects
    show("record inspect") { Post.find(1).inspect.gsub(/"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+ \+0000"/, "TIME") }
    show("relation inspect") { Post.where(id: 1).inspect.gsub(/"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+ \+0000"/, "TIME") }
    show("none inspect") { Post.none.inspect }
    show("association inspect") { Author.find(2).posts.inspect.gsub(/"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+ \+0000"/, "TIME") }
  end

  def self.writes(ann)
    show("save invalid") { Post.new(author: ann).save.inspect }
    show("errors") do
      p = Post.new(author: ann)
      p.valid?
      p.errors.full_messages.inspect
    end
    show("save! invalid") { Post.new(author: ann).save!.inspect }
    show("create invalid") { Post.create(author: ann, title: "").persisted?.inspect }
    show("create! invalid") { Post.create!(author: ann, title: "").inspect }
    show("update") { Post.find(3).update(views: 1).inspect }
    show("update invalid") { Post.find(3).update(title: "").inspect }
    show("update! invalid") { Post.find(3).update!(title: "").inspect }
    show("update_all") { Post.where(author_id: 2).update_all(views: 2).inspect }
    show("delete_all") { Comment.where(approved: false).delete_all.inspect }
    show("destroy") { Post.create!(author: ann, title: "Gone").destroy.destroyed?.inspect }
    show("destroy_all") { Post.where(title: "Nothing").destroy_all.inspect }
  end

  def self.associations
    show("has_many create") { Post.find(4).comments.create(body: "Hi").post_id.inspect }
    show("build") do
      p = Post.find(4)
      c = p.comments.build(body: "Built")
      [c.new_record?, c.post_id].inspect
    end
    show("<<") do
      p = Post.find(3)
      p.comments << Comment.new(body: "Pushed")
      p.comments.count.inspect
    end
    show("association count") { Post.find(1).comments.count.inspect }
    show("association cache") do
      p = Post.find(2)
      p.comments.to_a
      SQL.clear
      p.comments.size.inspect
    end
    show("belongs_to") { Comment.find(1).post.title.inspect }
    show("dependent destroy") do
      a = Author.create!(name: "Dee")
      a.posts.create!(title: "Temp").comments.create!(body: "x")
      a.destroy
      [Post.where(title: "Temp").count, Comment.where(body: "x").count].inspect
    end
  end

  def self.errors
    show("relation column") { Post.all.title.inspect }
    show("record missing method") { Post.first.nope.inspect }
    show("unknown attribute") { Post.new(nope: 1).inspect }
    show("unknown column") { Post.where(nope: 1).to_a.inspect }
    show("find nil") { Post.find(nil).inspect }
  end

  def self.more_queries(ann)
    show("where.not two keys") { Post.where.not(published: true, views: 0).order(:id).pluck(:title).inspect }
    show("where exclusive range") { Post.where(views: 5...20).order(:id).pluck(:title).inspect }
    show("where endless range") { Post.where(views: 12..).order(:id).pluck(:title).inspect }
    show("where one-element array") { Post.where(id: [1]).pluck(:title).inspect }
    show("where array with nil") { Post.where(body: ["First", nil]).order(:id).pluck(:title).inspect }
    show("or of two conditions") { Post.where(author_id: 1, published: true).or(Post.where(views: 0)).order(:id).pluck(:title).inspect }
    show("includes with references") { Post.includes(:author).where(authors: { name: "Ann" }).order(:id).map { |p| p.author.name }.inspect }
    show("preload has_many") { Post.preload(:comments).order(:id).map { |p| p.comments.size }.inspect }
    show("count with limit") { Post.limit(2).count.inspect }
    show("exists? with string") { Post.where("views > ?", 100).exists?.inspect }
    show("sum grouped") { Post.group(:author_id).sum(:views).inspect }
    show("average grouped") { Post.group(:author_id).average(:views).inspect }
    show("update_all hash") { Post.where(id: 3).update_all(published: true).inspect }
    show("touch") { Post.find(1).touch.inspect }
    show("increment!") { Post.find(1).increment!(:views).views.inspect }
    show("reload") { Post.find(1).reload.title.inspect }
    show("new attributes") { Post.new(author: ann).attributes.keys.inspect }
  end

  def self.transactions(ann)
    show("nested transaction") do
      Post.transaction do
        Post.transaction { raise ActiveRecord::Rollback }
        Post.count.inspect
      end
    end
    show("requires_new") do
      Post.transaction do
        Post.transaction(requires_new: true) do
          Post.create!(author: ann, title: "Sp")
          raise ActiveRecord::Rollback
        end
        Post.where(title: "Sp").count.inspect
      end
    end
    show("transaction raises") do
      begin
        Post.transaction do
          Post.create!(author: ann, title: "Raised")
          raise "boom"
        end
      rescue RuntimeError => e
        e.message
      end
      Post.where(title: "Raised").count.inspect
    end
  end

  def self.times(ann)
    t = Post.create!(author: ann, title: "Timed", created_at: Time.utc(2026, 1, 2, 3, 4, 5, 678901))
    show("time class") { Post.find(t.id).created_at.class.name.inspect }
    show("time zone") { Post.find(t.id).created_at.zone.inspect }
    show("Time.zone") { Time.zone.name.inspect }
    show("time inspect") { Post.find(t.id).created_at.inspect }
    show("time to_s") { Post.find(t.id).created_at.to_s.inspect }
    show("time iso8601") { Post.find(t.id).created_at.iso8601.inspect }
    show("time iso8601(3)") { Post.find(t.id).created_at.iso8601(3).inspect }
    show("time as_json") { Post.find(t.id).created_at.as_json.inspect }
    show("record as_json time") { Post.find(t.id).as_json(only: [:id, :created_at]).inspect }
    show("time parts") do
      c = Post.find(t.id).created_at
      [c.year, c.month, c.day, c.hour, c.min, c.sec, c.usec, c.wday, c.yday].inspect
    end
    show("time strftime") { Post.find(t.id).created_at.strftime("%Y-%m-%d %H:%M:%S.%6N %Z").inspect }
    show("time to_i") { Post.find(t.id).created_at.to_i.inspect }
    show("time plus") { (Post.find(t.id).created_at + 3600).inspect }
    show("time difference") do
      c = Post.find(t.id).created_at
      ((c + 90) - c).inspect
    end
    show("time compare") do
      c = Post.find(t.id).created_at
      [c < c + 1, c == Post.find(t.id).created_at, c > Time.utc(2025, 1, 1)].inspect
    end
    show("time utc") { Post.find(t.id).created_at.utc.inspect }
    show("time in_time_zone") { Post.find(t.id).created_at.in_time_zone("Eastern Time (US & Canada)").inspect }
    show("time in_time_zone to_s") { Post.find(t.id).created_at.in_time_zone("Tokyo").to_s.inspect }
    show("where time range") do
      c = Post.find(t.id).created_at
      Post.where(created_at: c..(c + 1)).count.inspect
    end
    show("time assign string") { Post.new(created_at: "2026-03-04 05:06:07").created_at.inspect }
  end

  def self.schema(ann)
    show("foreign key restricts") do
      a = Author.create!(name: "Fk")
      a.posts.create!(title: "Child")
      Author.where(id: a.id).delete_all.inspect
    end
    show("timestamps not null") { Post.insert_all([{ author_id: ann.id, title: "Raw" }], record_timestamps: false).inspect }
  end

  def self.notifications
    show("instrument") do
      got = []
      sub = ActiveSupport::Notifications.subscribe("parity.check") { |_n, _s, _f, _id, payload| got << payload[:n] }
      r = ActiveSupport::Notifications.instrument("parity.check", n: 7) { 42 }
      ActiveSupport::Notifications.unsubscribe(sub)
      [r, got].inspect
    end
  end
end
