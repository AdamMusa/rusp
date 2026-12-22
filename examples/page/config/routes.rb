Facet.routes do
  get "/rooms/:id", to: "rooms#show"
  get "/rooms/:id/messages.json", to: "rooms#messages"
end
