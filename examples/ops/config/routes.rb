Rusp.routes do
  root "pages#home"
  resources :notes
  cable "/cable"
  get "/ops/pid", to: "ops#pid"
  get "/ops/order", to: "ops#order"
  get "/ops/boom", to: "ops#boom"
  get "/ops/slow", to: "ops#slow"
  get "/ops/work", to: "ops#work"
  get "/ops/ticks", to: "ticks#show"
  get "/ops/secret", to: "ops#secret"
  post "/ops/enqueue", to: "ops#enqueue"
end
