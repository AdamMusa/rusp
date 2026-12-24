Facet.routes do
  resources :posts, only: [:index, :create]
  resources :dogs, only: [:index, :create]
  post "/dogs/transfer", to: "dogs#transfer"
  get "/replica/posts", to: "posts#replica"
  get "/replica/write", to: "posts#replica_write"
  get "/raw", to: "posts#raw"
  get "/events", to: "events#index"
  post "/events", to: "events#create"
end
