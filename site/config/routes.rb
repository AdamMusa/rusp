Rusp.routes do
  root "pages#home"
  get "/guides", to: "guides#index", as: :guides
  get "/guides/:slug", to: "guides#show", as: :guide
  get "/search.json", to: "search#index", as: :search_index
  get "/*path", to: "pages#not_found"
end

# `rusp export` writes every guide (the pages behind /guides/:slug).
Rusp.export_paths { Guides.all.map { |g| "/guides/" + g.slug } }
