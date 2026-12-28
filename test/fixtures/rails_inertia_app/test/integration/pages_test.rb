require "test_helper"

class PagesTest < ActionDispatch::IntegrationTest
  test "the home page as an Inertia visit" do
    get root_path, headers: { "X-Inertia" => "true", "X-Inertia-Version" => InertiaRails.configuration.version }
    assert_response :success
  end
end
