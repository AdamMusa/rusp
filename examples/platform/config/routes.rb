Facet.routes do
  root "pages#home"
  get "/flags/:name", to: "flags#show"
  get "/webhooks/ping", to: "pages#ping"
end
