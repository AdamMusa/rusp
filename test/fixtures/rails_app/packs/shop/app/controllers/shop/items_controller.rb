module Shop
  class ItemsController < ApplicationController
    def index
      @items = Item.order(:id)
    end
  end
end
