Facet.migration 20261223214700, "add fields to projects" do
  add_column :projects, :budget, :float
  add_column :projects, :active, :boolean, default: true
  add_column :projects, :api_token, :string
end
