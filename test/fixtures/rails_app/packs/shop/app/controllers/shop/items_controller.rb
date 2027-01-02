module Shop
  class ItemsController < ApplicationController
    allow_unauthenticated_access
    def index
      @items = Item.order(:id)
    end
  end
end
