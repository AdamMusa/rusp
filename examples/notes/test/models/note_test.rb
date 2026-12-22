require "test_helper"

class NoteTest < Facet::TestCase
  def test_fixtures_are_loaded
    assert_equal 2, Note.count
    assert_equal "Groceries", notes(:groceries).title
    assert notes(:groceries).pinned?
    refute notes(:ideas).pinned?
    assert_equal "Ideas: a list", notes(:ideas).title
  end

  def test_title_is_required
    note = Note.new(body: "no title")
    refute note.valid?
    assert_includes note.errors.full_messages, "Title can't be blank"
  end

  def test_create_changes_the_count
    assert_difference(-> { Note.count }) do
      Note.create(title: "One more")
    end
    assert_no_difference(-> { Note.count }) do
      Note.create(title: "")
    end
  end

  def test_each_test_starts_from_the_fixtures
    Note.create(title: "temporary")
    assert_equal 3, Note.count, "three notes"
  end

  def test_find_missing_raises
    assert_raises(Facet::RecordNotFound) { Note.find(999_999) }
  end

  test "update and reload" do
    n = notes(:ideas)
    n.update(title: "Better ideas")
    assert_equal "Better ideas", Note.find(n.id).title
  end
end
