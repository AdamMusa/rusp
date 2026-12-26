Rusp.routes do
  root "posts#index"
  get "/sign_up", to: "registrations#new", as: "sign_up"
  post "/sign_up", to: "registrations#create"
  get "/sign_in", to: "sessions#new", as: "sign_in"
  post "/sign_in", to: "sessions#create"
  delete "/sign_out", to: "sessions#destroy", as: "sign_out"
  get "/passwords/new", to: "passwords#new", as: "new_password"
  post "/passwords", to: "passwords#create"
  get "/passwords/:token/edit", to: "passwords#edit", as: "edit_password"
  patch "/passwords/:token", to: "passwords#update"

  resources :articles, only: [:new, :create, :show]
  resources :posts do
    resources :comments, only: [:create]
  end
  get "/posts/:id/raw", to: "posts#raw"
  get "/notifications", to: "notifications#index"
  post "/notifications/read", to: "notifications#read"
  get "/admin", to: "admin#index"

  namespace :api do
    post "/demo/jobs", to: "demo#jobs"
    get "/demo/stats", to: "demo#stats"
    post "/demo/counter", to: "demo#counter"
    get "/demo/cache", to: "demo#cache"
    get "/demo/cache_ops", to: "demo#cache_ops"
    get "/demo/presence", to: "demo#presence"
    post "/demo/make_admin", to: "demo#make_admin"
    get "/demo/instrumented", to: "demo#instrumented"
    post "/demo/batch", to: "demo#batch"
    post "/demo/chain", to: "demo#chain"
    get "/demo/chain/:id", to: "demo#chain_status"
    get "/demo/inbound", to: "demo#inbound"
    get "/demo/cached_page", to: "demo#cached_page"
    get "/demo/batch/:id", to: "demo#batch_status"
    post "/demo/batch/:id/cancel", to: "demo#batch_cancel"
    post "/demo/hook", to: "demo#hook"
    post "/demo/webhook", to: "demo#webhook"
    post "/demo/webhook_private", to: "demo#webhook_private"
  end
  cable "/cable"
end
