Rusp.routes do
  root "pages#home"
  get "/helpers", to: "pages#helpers"
  get "/i18n", to: "pages#i18n"
  get "/importmap", to: "pages#importmap"
  get "/live", to: "pages#live"
  post "/live/bump", to: "pages#bump"
  live "/live/products", ProductsLive
  live "/live/clock", ClockLive
  live "/live/parity", ParityLive
  post "/mail", to: "pages#mail"
  get "/catalog", to: "products#catalog"
  get "/fragments", to: "products#fragments"
  post "/fragments/rename", to: "products#rename"
  get "/memo", to: "pages#memo"
  resources :products, only: [:index, :new, :create, :show]
  resources :messages, only: [:index, :create, :destroy]
  cable "/cable"
end
