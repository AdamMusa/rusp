require "test_helper"

class PostTest < ActiveSupport::TestCase
  test "a post needs a title" do
    refute Post.new.valid?
    assert Post.new(title: "Hello").valid?
  end
end
