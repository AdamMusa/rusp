# The admin panel (docs/admin.md in Facet). Without an authorize rule or
# http_basic credentials it refuses everyone.
Facet::Admin.brand "Shop admin"
# Facet::Admin.mount "/admin"
Facet::Admin.authorize { |request, user| !user.nil? && user.admin? }
# A second lock in front of it (both must pass), e.g. on a staging host.
Facet::Admin.http_basic "ops", ENV["SHOP_ADMIN_PASSWORD"].to_s unless ENV["SHOP_ADMIN_PASSWORD"].to_s.empty?

# Dashboard widgets.
Facet::Admin.metric("Published products") { Product.published.count }
Facet::Admin.list("Low stock") do
  Product.where("stock < ?", 5).order(:stock).limit(5).map { |p| ["#{p.name} (#{p.stock})", "/admin/products/#{p.id}"] }
end
