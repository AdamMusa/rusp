Facet.routes do
  root "pages#home"
  get "/sign_up", to: "registrations#new", as: "sign_up"
  post "/sign_up", to: "registrations#create"
  get "/sign_in", to: "sessions#new", as: "sign_in"
  post "/sign_in", to: "sessions#create"
  delete "/sign_out", to: "sessions#destroy", as: "sign_out"
  get "/passwords/new", to: "passwords#new", as: "new_password"
  post "/passwords", to: "passwords#create"
  get "/passwords/:token/edit", to: "passwords#edit", as: "edit_password"
  patch "/passwords/:token", to: "passwords#update"
end
