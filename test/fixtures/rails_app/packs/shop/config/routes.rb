Rails.application.routes.draw do
  namespace :shop do
    resources :items, only: %i[ index ]
  end
end
