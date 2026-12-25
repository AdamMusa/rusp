# Run with `rusp test`. See docs/tooling.md in Rusp for the full DSL.
class PagesTest < Rusp::IntegrationTest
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
