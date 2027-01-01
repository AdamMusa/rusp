Rusp.routes do
  # The page at "/". Until the app has one, development shows Rusp's welcome page there.
  # root "posts#index"

  # Health status on /up: 200 once the app boots and serves, 503 when a probe fails.
  # For load balancers, uptime monitors and the Dockerfile's HEALTHCHECK (docs/modules.md).
  get "up" => "rusp/health#show", as: :rusp_health_check
  # health_probe :database                                       # SELECT 1 on every check
  # health_probe(:cache) { Rusp.cache.write("health", 1); true }
  resources :items, only: [:show, :create]
  cable "/cable"
end
