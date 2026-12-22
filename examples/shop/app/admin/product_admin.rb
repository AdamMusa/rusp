# The admin resource for Product (Products at /admin/products).
# `facet build` reads these declarations; see docs/admin.md in Facet.
class ProductAdmin < Facet::Admin::Resource
  menu "Catalog"
  title_field :name
  columns :id, :name, :category, :price, :status, :featured, :stock, :review_count, :created_at
  search :name, :description
  filters :category, :status, :featured, :released_on, :created_at
  scopes :in_stock, :published, :draft
  form :name, :sku, :description, :category, :price, :stock, :status, :featured, :released_on, :image
  export :id, :name, :sku, :category, :price, :status, :stock, :review_count
  sort :created_at, :desc
  per_page 10

  field :description, help: "Shown on the product page", rows: 4
  field :price, label: "Price (USD)"
  action :publish, label: "Publish", confirm: "Publish this product?"
  bulk_action :feature, label: "Feature"

  # A member action: answer a notice (or false when it did not happen).
  def publish(product)
    return false if product.published?
    product.status = "published"
    product.save && "Published #{product.name}."
  end

  def feature(products)
    products.each { |p| p.update(featured: true) }
    "Featured #{products.size} product(s)."
  end

  # A computed column.
  def review_count(product)
    product.reviews.count
  end
end
