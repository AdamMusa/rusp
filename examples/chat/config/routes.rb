Facet.routes do
  namespace :api do
    resources :messages, only: [:index, :create]
    resources :users, only: [:create]
    post "/login", to: "sessions#create"
    delete "/logout", to: "sessions#destroy"
    get "/me", to: "sessions#show"
  end
  cable "/cable"
  spa_fallback "index.html"
end
