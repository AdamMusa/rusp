# GET /search.json: the index the search box loads (titles, summaries and
# headings of every guide), built once per process.
class SearchController < ApplicationController
  def index
    render json: SearchIndex.json
  end
end
