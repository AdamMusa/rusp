Facet.migration 20261222170225, "seed" do
  execute "INSERT INTO categories (name, created_at, updated_at) VALUES ('Books', '2026-01-01 00:00:00', '2026-01-01 00:00:00'), ('Games', '2026-01-01 00:00:00', '2026-01-01 00:00:00')"
  execute "INSERT INTO products (name, price, category_id, size_bytes, released_on, kind, description, created_at, updated_at) VALUES " \
          "('Ruby Handbook', 39.5, 1, 2500000, '2025-03-01', 'physical', 'A <b>big</b> book', '2026-01-01 00:00:00', '2026-01-01 00:00:00'), " \
          "('Rails Atlas', 1234.5, 1, 1234567, '2024-11-20', 'digital', 'Maps', '2026-01-01 00:00:00', '2026-01-01 00:00:00'), " \
          "('Spinel Quest', 19.99, 2, 123, '2026-06-30', 'digital', 'A game', '2026-01-01 00:00:00', '2026-01-01 00:00:00')"
end
