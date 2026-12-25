Rusp.routes do
  get "/pid", to: "pages#pid"
  get "/items", to: "pages#items"
  get "/crash", to: "pages#crash"
end
