class FormLive < Rusp::Live
  def mount(params)
    @product = Product.new
    @errors = [""].first(0)
  end

  def validate(params)
    @product = Product.new(params.require(:product).permit(:name, :price))
    @errors = @product.valid? ? [""].first(0) : @product.errors.full_messages_for(:name)
  end

  def save(params)
    validate(params)
  end
end
