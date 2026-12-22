Facet.routes do
  root "pages#home"
  resources :authors
  get "/checks/:name", to: "checks#show"
  get "/stats", to: "checks#stats"
  post "/validate", to: "validations#create"

  namespace :api do
    resources :books, only: [:index, :show, :create, :update, :destroy]
  end
end
