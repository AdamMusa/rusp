Rusp.routes do
  resources :posts, only: [:index, :show, :create]
  get "/boom", to: "posts#boom"
  get "/notify", to: "posts#notify"
  get "/hello", to: "posts#hello"
end
