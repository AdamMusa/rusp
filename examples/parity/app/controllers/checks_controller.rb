# GET /checks/:name runs one Active Record parity scenario
# (app/helpers/parity_checks.rb) and renders what it observed as JSON.
class ChecksController < ApplicationController
  def index
    render json: { "checks" => ParityChecks::NAMES }
  end

  def show
    if params[:name].to_s == "class_site"
      # a relation chain on a model class (built once per worker): its
      # streamed JSON for each page against the plain query's records
      o = params[:o].to_i
      tags = Tag.order(id: :desc).limit(2).offset(o)
      want = Tag.all.order(id: :desc).limit(2).offset(o).to_a.map { |t| { "id" => t.id, "name" => t.name } }
      render json: { "site" => tags.to_json_with(only: [:id, :name]), "plain" => JSON.generate(want) }
      return
    end
    render json: ParityChecks.run(params[:name].to_s)
  rescue StandardError => e
    render json: { "error" => e.class.name.to_s + ": " + e.message, "backtrace" => (e.backtrace || []).first(8) }
  end
end
