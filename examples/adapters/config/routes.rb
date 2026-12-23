Facet.routes do
  root "checks#index"
  get "/checks/:name", to: "checks#show"
end
