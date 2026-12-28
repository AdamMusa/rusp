module RequestLogApp
  class Application < Rusp::Application
    config.filter_parameters += [:passw, :token]
  end
end
