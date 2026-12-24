Facet.routes do
  root "pages#home"
  get "/flags/:name", to: "flags#show"
  get "/webhooks/ping", to: "pages#ping"
  namespace :api do
    resources :projects
    resources :project_cards, only: [:index, :show]
  end

  # routing: redirects, constraints with fall-through, concerns, shallow nesting
  get "/old-flags/:name", to: redirect("/flags/%{name}")
  get "/legacy", to: redirect("https://example.com/new", status: 302)
  get "/projects/:id", to: "projects#show", constraints: { id: /\d+/ }
  get "/projects/:slug", to: "projects#by_slug"
  concern :taggable do
    resources :tags, only: [:index]
  end
  resources :boards, only: [:show], concerns: :taggable do
    resources :cards, only: [:index, :show], shallow: true
  end
end
