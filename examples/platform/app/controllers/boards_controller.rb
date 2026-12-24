class BoardsController < ApplicationController
  def show
    render plain: "board #{params[:id]} #{board_cards_path(params[:id])} #{board_tags_path(params[:id])}"
  end
end
