# Run with `bin/rusp test`: the pages answer, guides render from the docs,
# unknown paths get the designed 404.
class PagesControllerTest < Rusp::IntegrationTest
  def test_home
    get "/"
    assert_response :success
    assert_select_text "Rusp is a Ruby full-stack web framework built on top of Spinel."
  end

  def test_a_guide
    get "/guides/rails-guides"
    assert_response :success
    assert_select_text "Rusp and the Rails Guides"
  end

  def test_search_index
    get "/search.json"
    assert_response :success
    assert_includes json_response["pages"].map { |p| p["url"] }, "/guides/rails-guides"
  end

  def test_not_found
    get "/no/such/page"
    assert_response :missing
    assert_select_text "Page not found"
  end
end
