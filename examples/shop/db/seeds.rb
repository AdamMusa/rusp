# Demo data for the admin panel: `bin/shop db:seed` (idempotent).
Facet.seed do
  admin = User.find_or_initialize_by(email: "admin@example.com")
  if admin.new_record?
    admin.password = "password123"
    admin.admin = true
    admin.save!
  end
  staff = User.find_or_initialize_by(email: "staff@example.com")
  if staff.new_record?
    staff.password = "password123"
    staff.save!
  end
  books = Category.find_or_create_by(name: "Books") { |c| c.description = "Paper and ink" }
  tools = Category.find_or_create_by(name: "Tools") { |c| c.description = "Things that make things" }
  Category.find_or_create_by(name: "Empty") { |c| c.description = "Nothing here yet" }
  if Product.count == 0
    25.times do |i|
      Product.create!(name: "Widget #{i + 1}", description: "A fine widget, number #{i + 1}.", category_id: i.even? ? books.id : tools.id,
                      price: 10.0 + i, stock: i % 7, sku: "W-#{1000 + i}", status: i % 3 == 0 ? "published" : "draft",
                      released_on: "2026-0#{(i % 9) + 1}-15")
    end
    Product.create!(name: "Espresso grinder", description: "Burr grinder for coffee beans", category_id: tools.id, price: 199.0,
                    stock: 3, sku: "G-1", status: "published")
    p = Product.find_by(name: "Widget 1")
    Review.create!(product_id: p.id, author_name: "Ann", rating: 5, body: "Great widget")
    Review.create!(product_id: p.id, author_name: "Bob", rating: 3, body: "It is fine")
  end
end
