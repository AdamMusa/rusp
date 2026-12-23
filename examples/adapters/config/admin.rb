Facet::Admin.brand "Adapters"
Facet::Admin.authorize { |request, user| true }
Facet::Admin.metric("Books") { Book.count }
