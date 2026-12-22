module Api
end

# A JSON API over books: eager loading, enum filters, full-text search,
# pagination, param validation, optimistic locking.
class Api::BooksController < ApplicationController
  skip_forgery_protection
  before_action :set_book, only: [:show, :update, :destroy]
  rescue_from Facet::StaleObjectError, with: :stale

  # GET /api/books?status=published&q=coffee&page=2&per=5
  def index
    q0 = Facet::DB.query_count
    books = Book.includes(:author, :tags).order(:id)
    books = books.where(status: params[:status].to_s) unless params[:status].to_s.empty?
    books = books.search(params[:q].to_s) unless params[:q].to_s.empty?
    books = books.page(params[:page]).per(params[:per])
    list = books.map do |b|
      { "id" => b.id, "title" => b.title, "status" => b.status, "author" => b.author.name,
        "tags" => b.tags.map { |t| t.name } }
    end
    render json: { "books" => list, "meta" => books.pagination, "queries" => Facet::DB.query_count - q0 }
  end

  def show
    render json: @book.as_json(include: [:author, :tags])
  end

  def create
    errors = Facet::Validator.check(params, title: "required|max:120", author_id: "required|integer",
                                            pages: "nullable|integer|min:1", status: "nullable|in:draft,published,archived")
    if errors.any?
      render json: { "errors" => errors.to_h }, status: :unprocessable_entity
      return
    end
    book = Book.new(title: params[:title], author_id: params[:author_id], pages: params[:pages],
                    status: params[:status].to_s.empty? ? "draft" : params[:status].to_s)
    if book.save
      render json: book.as_json, status: :created
    else
      render json: { "errors" => book.errors.to_h }, status: :unprocessable_entity
    end
  end

  # PATCH /api/books/:id {"title": "...", "lock_version": 3}
  def update
    @book.lock_version = params[:lock_version] unless params[:lock_version].to_s.empty?
    @book.title = params[:title] unless params[:title].nil?
    @book.status = params[:status] unless params[:status].to_s.empty?
    if @book.save
      render json: @book.as_json
    else
      render json: { "errors" => @book.errors.to_h }, status: :unprocessable_entity
    end
  end

  def destroy
    @book.destroy
    head :no_content
  end

  private

  def set_book
    @book = Book.find(params[:id])
  end

  def stale(e)
    render json: { "error" => "This book was changed by someone else; reload and try again." }, status: :conflict
  end
end
