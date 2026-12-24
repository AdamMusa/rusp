# Rich text (has_rich_text): the content column keeps sanitized HTML.
Facet.migration 20261222165657, "create articles" do
  create_table :articles do |t|
    t.string :title
    t.text :content
    t.timestamps
  end
end
