# The admin resource for Category (Categories at /admin/categories).
class CategoryAdmin < Facet::Admin::Resource
  menu "Catalog"
  title_field :name
  columns :id, :name, :created_at
  search :name
  form :name, :description
  sort :name, :asc
end
