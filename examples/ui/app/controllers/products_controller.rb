class ProductsController < ApplicationController
  def index
    @products = Product.order(:name).to_a
    @page = Rusp::PageInfo.new(current_page: (params[:page] || 1).to_i, total_pages: 2)
  end

  # A display-only page: `rusp build` streams its loops straight off the
  # queries (?plain=1 renders the same template from loaded records).
  def catalog
    @rows = Product.order(:id)
    @items = Product.includes(:category).where.not(category_id: nil).order(id: :desc)
    if params[:plain]
      @rows = @rows.to_a
      @items = @items.to_a
    end
  end

  def show
    @product = Product.find(params[:id])
  end

  # Fragment caching: nested blocks (a category and its products) and a
  # cached collection; data-at tells a fresh render from a kept one.
  def fragments
    @category = Category.find((params[:category] || 1).to_i)
    @category_products = Product.where(category_id: @category.id).order(:id).to_a
    @rendered_at = (Time.now.to_f * 1_000_000).to_i.to_s
  end

  def rename
    Product.find(params[:id].to_i).update!(name: params[:name].to_s)
    head :no_content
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
