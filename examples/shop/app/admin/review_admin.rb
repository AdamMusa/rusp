# The admin resource for Review (Reviews at /admin/reviews).
class ReviewAdmin < Facet::Admin::Resource
  menu "Catalog"
  title_field :author_name
  columns :id, :author_name, :product, :rating, :created_at
  search :author_name, :body
  filters :product, :rating, :created_at
  form :product, :author_name, :rating, :body
  sort :created_at, :desc

  field :rating, choices: %w[1 2 3 4 5]
end
