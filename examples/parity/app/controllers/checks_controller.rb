# GET /checks/:name runs one Active Record parity scenario
# (app/helpers/parity_checks.rb) and renders what it observed as JSON.
class ChecksController < ApplicationController
  def index
    render json: { "checks" => ParityChecks::NAMES }
  end

  def show
    render json: ParityChecks.run(params[:name].to_s)
  rescue StandardError => e
    render json: { "error" => e.class.name.to_s + ": " + e.message, "backtrace" => (e.backtrace || []).first(8) }
  end
end
