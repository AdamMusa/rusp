class TagsController < ApplicationController
  def index
    render plain: "tags of board #{params[:board_id]}"
  end
end
