Rails.application.routes.draw do
  resource :session
  resources :passwords, param: :token
  resource :account, only: :show
  resources :notes, only: %i[ index show new create ]

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  get "up" => "rails/health#show", as: :rails_health_check

  root "notes#index"
end
