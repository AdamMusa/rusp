Facet.migration 20261222165655, "add admin to users" do
  add_column :users, :admin, :boolean, default: false
end
