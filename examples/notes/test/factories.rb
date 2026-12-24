# Factories for `facet test`: build(:note), create(:note, title: "x"),
# create_list(:note, 3), attributes_for(:note).
Facet.factory :note do
  title { |n| "Note #{n}" }
  body "Some text"
  pinned false
end

Facet.factory :pinned_note, class: "Note", parent: :note do
  pinned true
end
