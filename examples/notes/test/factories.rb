# Factories for `rusp test`: build(:note), create(:note, title: "x"),
# create_list(:note, 3), attributes_for(:note).
Rusp.factory :note do
  title { |n| "Note #{n}" }
  body "Some text"
  pinned false
end

Rusp.factory :pinned_note, class: "Note", parent: :note do
  pinned true
end
