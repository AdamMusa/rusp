class BookAdmin < Facet::Admin::Resource
  title_field :title
  columns :id, :title, :author, :pages, :price, :in_print, :published_on
  search :title, :notes
  filters :author, :in_print
  form :title, :author, :pages, :price, :in_print, :notes, :published_on
end
