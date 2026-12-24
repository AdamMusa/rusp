class EventsController < ApplicationController
  def index
    names = ActiveRecord::Base.connected_to(shard: shard) { Event.order(:id).pluck(:name) }
    render json: { shard: shard.to_s, names: names }
  end

  def create
    e = ActiveRecord::Base.connected_to(shard: shard) do
      ActiveRecord::Base.current_shard.to_s + ":" + Event.create!(name: params[:name]).id.to_s
    end
    render json: { created: e }, status: :created
  end

  private

  def shard
    (params[:shard] || "default").to_s
  end
end
