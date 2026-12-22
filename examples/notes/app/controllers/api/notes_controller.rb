module Api
end

# JSON API next to the HTML scaffold: GET /api/notes, GET /api/notes/:id
class Api::NotesController < ApplicationController
  skip_forgery_protection
  rescue_from Facet::RecordNotFound, with: :not_found

  def index
    render json: Note.order(created_at: :desc).as_json
  end

  def show
    render json: Note.find(params[:id]).as_json
  end

  private

  def not_found(error)
    render json: { error: error.message }, status: :not_found
  end
end
