Facet.routes do
  resources :posts, only: [:index, :create]
  resources :dogs, only: [:index, :create]
  post "/dogs/transfer", to: "dogs#transfer"
  get "/replica/posts", to: "posts#replica"
  get "/replica/write", to: "posts#replica_write"
  get "/raw", to: "posts#raw"
  get "/sneaky", to: "posts#sneaky"
  get "/events", to: "events#index"
  post "/events", to: "events#create"
  get "/events/current", to: "events#current"
  get "/live/shard", to: "live#shard"
end
