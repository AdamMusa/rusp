Rusp.routes do
  root "posts#index"
  resources :posts do
    resources :comments, only: [:index, :create]
  end
  get "/about", to: "pages#about", as: :about
end
