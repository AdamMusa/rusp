Facet.routes do
  root "pages#home"
  get "/info", to: "pages#info"
  get "/go", to: "pages#go"
  get "/cached", to: "pages#cached"
  get "/cookies", to: "pages#show_cookies"
  post "/cookies", to: "pages#set_cookies"
  get "/fetch", to: "pages#fetch"
  get "/stats", to: "pages#stats"

  resources :users do
    member do
      get :avatar
      delete :photos, to: "users#purge_photos"
    end
  end

  get "/login", to: "sessions#new"
  post "/login", to: "sessions#create"
  delete "/logout", to: "sessions#destroy"
  get "/me", to: "sessions#show"

  get "/downloads/report", to: "downloads#report"
  get "/downloads/file", to: "downloads#file"
  get "/admin", to: "admin#index"
  post "/header_only", to: "header_only#create"
end
