# A test app: the dashboard and the admin panel are open to everyone.
Rusp.dashboard authorize: ->(c) { true }
