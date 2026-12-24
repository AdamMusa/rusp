class CardsController < ApplicationController
  def index
    render plain: "cards of board #{params[:board_id]}"
  end

  def show
    render plain: "card #{params[:id]} at #{card_path(params[:id])}"
  end
end
