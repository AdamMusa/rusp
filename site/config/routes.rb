Rusp.routes do
  root "pages#home"
  get "/guides", to: "guides#index", as: :guides
  get "/guides/:slug", to: "guides#show", as: :guide
  get "/*path", to: "pages#not_found"
end
