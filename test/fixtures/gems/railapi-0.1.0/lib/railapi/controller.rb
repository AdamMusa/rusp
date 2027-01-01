module Railapi
  module Helper
    def railapi_tag
      "railapi"
    end
  end

  module Controller
    extend ActiveSupport::Concern

    included do
      helper ::Railapi::Helper
    end

    def railapi_header
      request.headers["X-Railapi"]
    end

    def railapi_flag(prop)
      prop.try(:deferred?) || prop&.try(:once?)
    end
  end
end
