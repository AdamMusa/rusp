class ItemsController < ApplicationController
  # GET /items/:id (HTML) and /items/:id.json
  def show
    @item = Item.find(params[:id])
    respond_to do |format|
      format.html
      format.json { render json: { id: @item.id, name: @item.name, qty: @item.qty } }
    end
  end

  # POST /items (form: 303 to the new item) and /items.json (201 with it)
  def create
    @item = Item.new(item_params)
    respond_to do |format|
      if @item.save
        format.html { redirect_to item_path(@item), status: :see_other }
        format.json { render json: { id: @item.id, name: @item.name, qty: @item.qty }, status: :created }
      else
        format.html { head :unprocessable_entity }
        format.json { render json: @item.errors, status: :unprocessable_entity }
      end
    end
  end

  private

  def item_params
    params.require(:item).permit(:name, :qty)
  end
end
