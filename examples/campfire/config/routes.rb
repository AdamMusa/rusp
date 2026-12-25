# once-campfire's config/routes.rb, path for path.
Rusp.routes do
  root "welcome#show"

  get "/first_run", to: "first_runs#show"
  post "/first_run", to: "first_runs#create"

  get "/session/new", to: "sessions#new"
  post "/session", to: "sessions#create"
  delete "/session", to: "sessions#destroy"
  get "/session/transfers/:id", to: "sessions/transfers#show"
  match "/session/transfers/:id", to: "sessions/transfers#update", via: [:put, :patch]

  get "/account/edit", to: "accounts#edit"
  match "/account", to: "accounts#update", via: [:put, :patch]
  get "/account/users", to: "account_users#index"
  match "/account/users/:id", to: "account_users#update", via: [:put, :patch]
  delete "/account/users/:id", to: "account_users#destroy"
  get "/account/bots", to: "accounts/bots#index"
  get "/account/bots/new", to: "accounts/bots#new"
  post "/account/bots", to: "accounts/bots#create"
  get "/account/bots/:id/edit", to: "accounts/bots#edit"
  match "/account/bots/:id", to: "accounts/bots#update", via: [:put, :patch]
  delete "/account/bots/:id", to: "accounts/bots#destroy"
  match "/account/bots/:bot_id/key", to: "accounts/bot_keys#update", via: [:put, :patch]
  post "/account/join_code", to: "accounts/join_codes#create"
  get "/account/logo", to: "accounts/logos#show"
  delete "/account/logo", to: "accounts/logos#destroy"
  get "/account/custom_styles/edit", to: "accounts/custom_styles#edit"
  match "/account/custom_styles", to: "accounts/custom_styles#update", via: [:put, :patch]

  get "/join/:join_code", to: "users#new"
  post "/join/:join_code", to: "users#create"

  get "/qr_code/:id", to: "qr_codes#show"

  get "/users/me/sidebar", to: "users/sidebars#show"
  get "/users/me/profile", to: "users/profiles#show"
  match "/users/me/profile", to: "users/profiles#update", via: [:put, :patch]
  get "/users/me/push_subscriptions", to: "users/push_subscriptions#index"
  post "/users/me/push_subscriptions", to: "users/push_subscriptions#create"
  delete "/users/me/push_subscriptions/:id", to: "users/push_subscriptions#destroy"
  get "/users/:id", to: "users#show"
  get "/users/:user_id/avatar", to: "users/avatars#show"
  delete "/users/:user_id/avatar", to: "users/avatars#destroy"
  post "/users/:user_id/ban", to: "users/bans#create"
  delete "/users/:user_id/ban", to: "users/bans#destroy"

  get "/autocompletable/users", to: "autocompletable_users#index"

  get "/rooms", to: "rooms#index"
  get "/rooms/opens/new", to: "rooms/opens#new"
  post "/rooms/opens", to: "rooms/opens#create"
  get "/rooms/opens/:id", to: "rooms/opens#show"
  get "/rooms/opens/:id/edit", to: "rooms/opens#edit"
  match "/rooms/opens/:id", to: "rooms/opens#update", via: [:put, :patch]
  get "/rooms/closeds/new", to: "rooms/closeds#new"
  post "/rooms/closeds", to: "rooms/closeds#create"
  get "/rooms/closeds/:id", to: "rooms/closeds#show"
  get "/rooms/closeds/:id/edit", to: "rooms/closeds#edit"
  match "/rooms/closeds/:id", to: "rooms/closeds#update", via: [:put, :patch]
  get "/rooms/directs/new", to: "rooms/directs#new"
  post "/rooms/directs", to: "rooms/directs#create"
  get "/rooms/directs/:id/edit", to: "rooms/directs#edit"
  delete "/rooms/directs/:id", to: "rooms/directs#destroy"

  get "/rooms/:id", to: "rooms#show"
  delete "/rooms/:id", to: "rooms#destroy"
  get "/rooms/:room_id/:at", to: "rooms#show", constraints: { at: /@\d+/ }
  get "/rooms/:room_id/refresh", to: "rooms/refreshes#show"
  get "/rooms/:room_id/involvement", to: "rooms/involvements#show"
  match "/rooms/:room_id/involvement", to: "rooms/involvements#update", via: [:put, :patch]

  get "/rooms/:room_id/messages", to: "messages#index"
  post "/rooms/:room_id/messages", to: "messages#create"
  get "/rooms/:room_id/messages/:id", to: "messages#show"
  get "/rooms/:room_id/messages/:id/edit", to: "messages#edit"
  match "/rooms/:room_id/messages/:id", to: "messages#update", via: [:put, :patch]
  delete "/rooms/:room_id/messages/:id", to: "messages#destroy"

  # The bot API: the key is in the path (curl -d 'Hello!' .../rooms/1/2-abc/messages)
  get "/rooms/:room_id/:bot_key/messages", to: "bot_messages#index", constraints: { bot_key: /\d+-[A-Za-z0-9]+/ }
  post "/rooms/:room_id/:bot_key/messages", to: "bot_messages#create", constraints: { bot_key: /\d+-[A-Za-z0-9]+/ }
  match "/rooms/:room_id/:bot_key/messages/:id", to: "bot_messages#update", via: [:put, :patch], constraints: { bot_key: /\d+-[A-Za-z0-9]+/ }
  delete "/rooms/:room_id/:bot_key/messages/:id", to: "bot_messages#destroy", constraints: { bot_key: /\d+-[A-Za-z0-9]+/ }
  post "/rooms/:room_id/:bot_key/messages/:message_id/boosts", to: "bot_boosts#create", constraints: { bot_key: /\d+-[A-Za-z0-9]+/ }
  delete "/rooms/:room_id/:bot_key/messages/:message_id/boosts/:id", to: "bot_boosts#destroy", constraints: { bot_key: /\d+-[A-Za-z0-9]+/ }

  get "/messages/:message_id/boosts", to: "boosts#index"
  get "/messages/:message_id/boosts/new", to: "boosts#new"
  post "/messages/:message_id/boosts", to: "boosts#create"
  delete "/messages/:message_id/boosts/:id", to: "boosts#destroy"

  get "/searches", to: "searches#index"
  post "/searches", to: "searches#create"
  delete "/searches/clear", to: "searches#clear"

  post "/unfurl_link", to: "unfurl_links#create"

  get "/webmanifest", to: "pwa#manifest"
  get "/service-worker", to: "pwa#service_worker"

  # Uploaded files (the original app: /rails/active_storage/...)
  get "/files/:id/:key/representation", to: "files#representation"
  get "/files/:id/:key/:filename", to: "files#show"

  get "/up", to: "health#show"

  cable "/cable"
end
