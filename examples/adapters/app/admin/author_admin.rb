class AuthorAdmin < Facet::Admin::Resource
  title_field :name
  columns :id, :name, :email, :created_at
  search :name, :email
  form :name, :email
end
