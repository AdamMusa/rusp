# A test app: the dashboard and the admin panel are open to everyone.
Facet.dashboard authorize: ->(c) { true }
