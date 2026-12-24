require "test_helper"

# Driving the pages like a user (Facet::SystemTest: no browser, no JS).
class NotesSystemTest < Facet::SystemTest
  def test_create_a_note_through_the_form
    visit "/notes"
    click_link "New note"
    assert_current_path "/notes/new"
    fill_in "Title", with: "From the form"
    fill_in "note[body]", with: "typed & submitted"
    check "Pinned"
    click_button "Create Note"
    assert_current_path "/notes/#{Note.last.id}"
    assert_text "Note was successfully created."
    assert_text "typed & submitted"
    assert_equal true, Note.last.pinned
  end

  def test_validation_errors_rerender_the_form
    visit "/notes/new"
    click_button
    assert_text "Title can't be blank"
    assert_selector "input[aria-invalid=\"true\"]"
    assert_field "Title", with: ""
  end

  def test_edit_and_destroy
    note = notes(:groceries)
    visit "/notes"
    within("tbody") { click_link "Edit" }
    assert_current_path "/notes/#{note.id}/edit"
    assert_field "Title", with: "Groceries"
    fill_in "Title", with: "Shopping list"
    uncheck "Pinned"
    click_on "Update Note"
    assert_text "Shopping list"
    assert_equal false, note.reload.pinned
    click_button "Destroy"
    assert_current_path "/notes"
    assert_no_text "Shopping list"
    assert_selector "h1", text: "Notes", count: 1
    assert_link "New note", href: "/notes/new"
  end
end
