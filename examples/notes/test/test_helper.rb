# Loaded before every test file. Reopen Rusp::TestCase to share helpers.
class Rusp::TestCase
  def create_note(title = sequence("note"), body: "body")
    Note.create!(title: title, body: body)
  end
end
