Rusp.routes do
  root "pages#home"
  get "/guides", to: "guides#index", as: :guides
  get "/guides/:slug", to: "guides#show", as: :guide
  get "/search.json", to: "search#index", as: :search_index
  get "/*path", to: "pages#not_found"
end
