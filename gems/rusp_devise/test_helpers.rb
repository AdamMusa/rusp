# Devise's test helpers over rusp test's sessions (loaded in the test
# program only: integration.rusp's test_file line).
#
#   class ActionDispatch::IntegrationTest
#     include Devise::Test::IntegrationHelpers
#   end
#   sign_in users(:one)   /   sign_out :user
module Devise
  module Test
    module IntegrationHelpers
      def sign_in(resource, scope: nil)
        data = Rusp::Testing.session_data(cookies["_rusp_session"].to_s)
        data["rusp_devise.user"] = resource.id.to_s
        cookies["_rusp_session"] = Rusp::Testing.session_cookie(data)
        nil
      end

      def sign_out(_scope_or_resource = nil)
        data = Rusp::Testing.session_data(cookies["_rusp_session"].to_s)
        data.delete("rusp_devise.user")
        cookies["_rusp_session"] = Rusp::Testing.session_cookie(data)
        nil
      end
    end

    ControllerHelpers = IntegrationHelpers
  end
end
