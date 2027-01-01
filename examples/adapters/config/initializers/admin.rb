Rusp::Admin.brand "Adapters"
Rusp::Admin.authorize { |request, user| true }
Rusp::Admin.metric("Books") { Book.count }
