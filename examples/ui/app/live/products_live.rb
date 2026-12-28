# A live page (`live "/live/products"` in config/routes.rb): a stream of
# products, handle_params for ?sort=, a form validated as the user types.
class ProductsLive < Rusp::Live
  def mount(params)
    @sort = "name"
    @name = ""
    @errors = [""].first(0)
    @count = Product.count
    self.page_title = "Products"
    @attached = [""].first(0)
    allow_upload :notes, accept: %w[.txt .md], max_entries: 2, max_file_size: 200_000
    stream :products, Product.order(:name).to_a
  end

  # Uploaded over the WebSocket; complete files handed over here.
  def attach
    consume_uploads(:notes) { |file, entry| @attached << "#{entry.name}: #{File.read(file.path).size} bytes" }
  end

  def handle_params(params, uri)
    sort = params[:sort].to_s == "price" ? "price" : "name"
    return if sort == @sort
    @sort = sort
    stream :products, (sort == "price" ? Product.order(:price) : Product.order(:name)).to_a, reset: true
  end

  def validate(params)
    @name = params[:name].to_s
    product = Product.new(name: @name)
    @errors = product.valid? ? [""].first(0) : product.errors.full_messages
  end

  def save(params)
    product = Product.new(name: params[:name].to_s, price: 1.0, category_id: Category.first.id)
    if product.save
      @name = ""
      @errors = [""].first(0)
      @count = Product.count
      stream_insert :products, product, at: 0
    else
      @name = params[:name].to_s
      @errors = product.errors.full_messages
    end
  end

  def remove(params)
    product = Product.find_by(id: params[:id].to_i)
    return if product.nil?
    product.destroy
    @count = Product.count
    stream_delete :products, product
  end
end
