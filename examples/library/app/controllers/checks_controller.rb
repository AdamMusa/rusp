# GET /checks/:name runs one data-layer scenario (app/helpers/library_checks.rb).
class ChecksController < ApplicationController
  skip_forgery_protection

  def show
    render json: LibraryChecks.run(params[:name].to_s)
  end

  # Row counts (the seeds test reads them).
  def stats
    render json: { "authors" => Author.count, "books" => Book.count, "tags" => Tag.count,
                   "taggings" => Tagging.count, "categories" => Category.count }
  end
end
