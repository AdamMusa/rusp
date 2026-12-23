require "test_helper"

class FactoryTest < Facet::TestCase
  def test_build_create_and_lists
    n = build(:note)
    assert n.new_record?
    assert_match(/\ANote \d+\z/, n.title)
    c = create(:note, title: "Custom")
    assert c.persisted?
    assert_equal "Custom", Note.find(c.id).title
    assert_equal true, create(:pinned_note).pinned, "a child factory overrides its parent"
    list = create_list(:note, 3, body: "x")
    assert_equal 3, list.size
    refute_equal list[0].title, list[1].title, "each build gets the next n"
    assert_equal "x", list[2].body
    assert_equal "Some text", attributes_for(:note)["body"]
  end
end
