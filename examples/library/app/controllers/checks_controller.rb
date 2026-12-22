# GET /checks/:name runs one data-layer scenario (app/helpers/library_checks.rb).
class ChecksController < ApplicationController
  skip_forgery_protection

  def show
    render json: LibraryChecks.run(params[:name].to_s)
  end

  # What db/seeds.rb creates (the seeds test reads it).
  def stats
    titles = ["The Left Hand of Darkness", "The Dispossessed", "Dune"]
    books = Book.where(title: titles)
    render json: { "seed_authors" => Author.where(name: ["Ursula K. Le Guin", "Frank Herbert"]).count,
                   "seed_books" => books.count,
                   "seed_taggings" => Tagging.where(book_id: books.select(:id)).count,
                   "seed_categorized" => Book.joins(:categories).where(title: titles).count,
                   "dune_pages" => Book.find_by(title: "Dune").pages }
  end
end
