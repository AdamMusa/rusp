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

    def railapi_json(x)
      x.to_json.html_safe
    end

    def railapi_remember(v)
      session[:railapi] = { "v" => v } if v
      session[:railapi_seen] ||= 1
      cookies["RAILAPI"] = v.to_s
      request.format.html? && session[:railapi].present?
    end

    module ClassMethods
      def railapi_share(data)
        before_action do
          @railapi = data
        end
      end
    end
  end
end
