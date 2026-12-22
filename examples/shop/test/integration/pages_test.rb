# Run with `facet test`. See docs/tooling.md in Facet for the full DSL.
class PagesTest < Facet::IntegrationTest
  def test_home
    get "/"
    assert_response :success
    assert_select_text "Welcome to Shop"
  end

  def test_health_check
    get "/up"
    assert_response :success
  end
end
