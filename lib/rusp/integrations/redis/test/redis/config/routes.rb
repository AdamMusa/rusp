Rusp.routes do
  get "/cache/:key", to: "demo#read"
  post "/cache/:key", to: "demo#write"
  post "/counter/:key", to: "demo#counter"
  post "/cache_clear", to: "demo#clear"
  get "/cache_ops", to: "demo#cache_ops"
  post "/broadcast", to: "demo#broadcast"
  post "/jobs", to: "demo#jobs"
  get "/jobs/counts", to: "demo#counts"
  get "/limited", to: "demo#limited"
  get "/throttle", to: "demo#throttle"
  get "/events", to: "events#index"
end
