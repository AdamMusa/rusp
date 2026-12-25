class PostsController < ApplicationController
  def index
    render json: { titles: Post.order(:id).pluck(:title), count: Post.count, role: ActiveRecord::Base.current_role.to_s }
  end

  def create
    post = Post.create!(title: params[:title])
    render json: { id: post.id }, status: :created
  end

  # Reads in the reading role go to primary_replica.
  def replica
    titles = ActiveRecord::Base.connected_to(role: :reading) { Post.order(:id).pluck(:title) }
    render json: { titles: titles }
  end

  def replica_write
    ActiveRecord::Base.connected_to(role: :reading) { Post.create!(title: "nope") }
    render plain: "wrote"
  rescue Facet::ReadOnlyError => e
    render plain: e.message, status: :conflict
  end

  # Writes the classifier must see through, under prevent_writes; and
  # reads it must still let run.
  def sneaky
    writes = ["WITH x AS (SELECT 1) DELETE FROM posts WHERE title = 'never'", "PRAGMA user_version = 7",
              "EXPLAIN ANALYZE DELETE FROM posts WHERE title = 'never'", "SELECT 1; DELETE FROM posts WHERE title = 'never'",
              "with x as (select 1) update posts set title = 'x' where title = 'never'"]
    reads = ["WITH x AS (SELECT 1) SELECT * FROM x", "PRAGMA user_version", "SELECT title FROM posts WHERE title = 'insert into x'",
             "EXPLAIN SELECT 1"]
    run = lambda do |s|
      begin
        Facet.connected_to(prevent_writes: true) { Facet::DB.execute(s) }
        "ran"
      rescue Facet::ReadOnlyError
        "refused"
      rescue StandardError
        "error"
      end
    end
    render json: { writes: writes.map { |s| run.call(s) }, reads: reads.map { |s| run.call(s) } }
  end

  # Raw SQL pinned to a database.
  def raw
    n = Facet.connected_to(database: :animals) { Facet::DB.value("SELECT COUNT(*) FROM dogs") }
    tables = Facet.connected_to(database: :animals) { Facet::DB.table_names }
    render json: { dogs: n, animals_tables: tables, primary_tables: Facet::DB.table_names }
  end
end
