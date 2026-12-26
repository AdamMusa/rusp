Rusp.routes do
  root "pages#home"
  get "/info", to: "pages#info"
  get "/go", to: "pages#go"
  get "/cached", to: "pages#cached"
  get "/cached/viewer", to: "pages#viewer_cached"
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
  get "/downloads/big", to: "downloads#big"

  get "/streams/ticker", to: "streams#ticker"
  get "/streams/chunks", to: "streams#chunks"
  get "/streams/big", to: "streams#big"
  get "/streams/feed", to: "streams#feed"
  get "/streams/announce", to: "streams#announce"
  get "/streams/forever", to: "streams#forever"
  get "/streams/export", to: "streams#export"
  get "/streams/normal", to: "streams#normal"
  get "/streams/boom", to: "streams#boom"
end
