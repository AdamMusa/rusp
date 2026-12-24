class FlagsController < ApplicationController
  # GET /flags/dark_mode?actor=User:5 -> {"name":..., "active":...}
  def show
    actor = params[:actor].to_s
    render json: { "name" => params[:name].to_s,
                   "active" => Facet::Feature.active?(params[:name].to_s, actor.empty? ? nil : actor),
                   "helper" => feature_active_for?(params[:name].to_s, actor.empty? ? nil : actor) }
  end
end
