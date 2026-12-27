Rails.application.routes.draw do
  get "posts/summary" => "posts#summary"
  resources :posts, only: %i[ index ]
end
