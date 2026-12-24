Facet.routes do
  root "pages#home"
  get "/helpers", to: "pages#helpers"
  get "/i18n", to: "pages#i18n"
  get "/importmap", to: "pages#importmap"
  get "/live", to: "pages#live"
  post "/live/bump", to: "pages#bump"
  post "/mail", to: "pages#mail"
  get "/catalog", to: "products#catalog"
  resources :products, only: [:index, :new, :create, :show]
  resources :messages, only: [:index, :create, :destroy]
  cable "/cable"
end
