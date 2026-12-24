class SearchesController < ApplicationController
  before_action :deny_bots

  def index
    q = query
    @query = q.strip.empty? ? nil : q
    return if cache_page("search:" + current_user.id.to_s + ":" + q)
    @messages = @query.nil? ? [] : SearchesController.search(current_user, q)
    @recent_searches = Search.where(user_id: current_user.id).order(updated_at: :desc).to_a
    @return_to_room = last_room_visited
    @page_title = "Search"
    @body_class = "sidebar searches"
  end

  def create
    q = query
    Search.record(current_user, q) unless q.strip.empty?
    redirect_to "/searches?q=" + Campfire.url_encode(q)
  end

  def clear
    Search.where(user_id: current_user.id).delete_all
    redirect_to "/searches"
  end

  # The last 100 matches in the viewer's rooms, oldest first.
  def self.search(user, q)
    ids = Facet::DB.execute("SELECT m.id FROM messages m JOIN message_search_index idx ON idx.rowid = m.id JOIN memberships mm ON mm.room_id = m.room_id " \
                            "WHERE mm.user_id = ? AND idx.body MATCH ? ORDER BY m.id DESC LIMIT 100", [user.id, q]).map { |r| r["id"].to_i }
    return [] if ids.empty?
    Message.where(id: ids).order(:id).to_a
  rescue Facet::SQLiteError
    []
  end

  private

  # params[:q] with everything but word characters turned into spaces (FTS5 syntax stays out)
  def query
    params[:q].to_s.gsub(/[^\p{Word}]/, " ")
  end
end
