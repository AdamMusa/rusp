require "test_helper"

class NoteTest < ActiveSupport::TestCase
  test "a title is required" do
    assert_not Note.new.valid?
  end
end
