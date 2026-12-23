# GET /checks/:name runs one scenario (app/helpers/adapter_checks.rb) and
# renders what it observed as JSON.
class ChecksController < ApplicationController
  def index
    render json: { "adapter" => Facet::DB.adapter_name }
  end

  def show
    render json: AdapterChecks.run(params[:name].to_s, params[:id].to_s, params[:ms].to_s)
  rescue StandardError => e
    render json: { "error" => e.class.name.to_s + ": " + e.message, "backtrace" => (e.backtrace || []).first(8) }
  end
end
