Rusp.routes do
  root "pages#home"
  get "/*path", to: "pages#not_found"
end
