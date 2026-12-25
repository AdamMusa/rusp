Facet.routes do
  # Inertia pages: Facet controllers render React components.
  root "pages#home"
  get "/dashboard", to: "dashboard#show"
  get "/login", to: "sessions#new"
  post "/login", to: "sessions#create"
  delete "/logout", to: "sessions#destroy"
  post "/todos", to: "todos#create"
  delete "/todos/:id", to: "todos#destroy"
  get "/docs", to: "pages#docs" # an external redirect (inertia_location)

  # A JSON API, for the single-page app (and anything else).
  namespace :api do
    resources :todos, only: [:index, :show]
  end

  # The single-page app (frontend/index.html): any other GET under /app
  # that asks for HTML gets its index.html; its client-side router does the rest.
  spa "/app"
end
