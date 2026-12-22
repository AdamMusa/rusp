Facet.routes do
  root "pages#home"
  resources :notes

  namespace :api do
    resources :notes, only: [:index, :show]
  end
end
