class ProductsController < ApplicationController
  def index
    @products = Product.order(:name).to_a
    @page = Facet::PageInfo.new(current_page: (params[:page] || 1).to_i, total_pages: 2)
  end

  def show
    @product = Product.find(params[:id])
  end

  def new
    @product = Product.new
    @categories = Category.order(:name).to_a
  end

  def create
    @product = Product.new(product_params)
    if @product.save
      redirect_to @product, notice: t("products.created", name: @product.name)
    else
      @categories = Category.order(:name).to_a
      render :new, status: :unprocessable_entity
    end
  end

  private

  def product_params
    params.require(:product).permit(:name, :price, :category_id, :size_bytes, :released_on, :kind, :description)
  end
end
