Facet.routes do
  resources :articles, only: [:index, :show, :create, :update, :destroy]
end
