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

  # Raw SQL pinned to a database.
  def raw
    n = Facet.connected_to(database: :animals) { Facet::DB.value("SELECT COUNT(*) FROM dogs") }
    tables = Facet.connected_to(database: :animals) { Facet::DB.table_names }
    render json: { dogs: n, animals_tables: tables, primary_tables: Facet::DB.table_names }
  end
end
