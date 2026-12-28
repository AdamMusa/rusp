Rusp.routes do
  root "pages#home"
  get "/version", to: "pages#version"
  get "/encrypted", to: "pages#encrypted"
  post "/notes", to: "notes#create"
  post "/notes/base", to: "notes#base"
  post "/notes/first", to: "notes#first"
  put "/notes/:id", to: "notes#update"
  delete "/session", to: "notes#sign_out"
  get "/away", to: "pages#away"
end
