# Loaded before every test file. Reopen Facet::TestCase to share helpers.
class Facet::TestCase
  def create_note(title = sequence("note"), body: "body")
    Note.create!(title: title, body: body)
  end
end
