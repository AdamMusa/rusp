# The InertiaRails namespace: the configuration object and prop helpers
# an existing app's initializer, controllers and tests call, over the
# settings of inertia.rb.
#
#   # config/initializers/inertia_rails.rb
#   InertiaRails.configure do |config|
#     config.version = "2026-12-24"        # default: the frontend build's digest
#     config.encrypt_history = true
#     config.root_dom_id = "app"
#     config.use_script_element_for_initial_page = true
#   end
#
#   # a test
#   get "/", headers: { "X-Inertia" => "true", "X-Inertia-Version" => InertiaRails.configuration.version }
#
# Settings with no counterpart (server-side rendering, a parent
# controller) are accepted and have no effect.
module InertiaRails
  class Configuration
    def initialize
      @default_render = false
      @deep_merge_shared_data = false
      @always_include_errors_hash = true
      @ssr_enabled = false
    end

    #: () -> String
    def version
      Rusp.inertia_version
    end

    # A String, a number or a lambda (called once, here).
    def version=(v)
      s = v.is_a?(Proc) ? v.call.to_s : v.to_s
      Rusp.inertia(version: s)
    end

    def encrypt_history
      $rusp_inertia_encrypt
    end

    def encrypt_history=(v)
      Rusp.inertia(encrypt_history: v ? true : false)
    end

    def root_dom_id
      $rusp_inertia_root
    end

    def root_dom_id=(v)
      Rusp.inertia(root: v.to_s)
    end

    def use_script_element_for_initial_page
      $rusp_inertia_initial == 1
    end

    def use_script_element_for_initial_page=(v)
      Rusp.inertia(initial_page: v ? "script" : "attribute")
    end

    # A layout name; true (the controller's own layout) or false keep Rusp's.
    def layout=(v)
      Rusp.inertia(layout: v.to_s) if v.is_a?(String) || v.is_a?(Symbol)
    end

    def default_render; @default_render; end
    def default_render=(v); @default_render = v ? true : false; end
    def deep_merge_shared_data; @deep_merge_shared_data; end
    def deep_merge_shared_data=(v); @deep_merge_shared_data = v ? true : false; end
    def always_include_errors_hash; @always_include_errors_hash; end
    def always_include_errors_hash=(v); @always_include_errors_hash = true; end
    def ssr_enabled; @ssr_enabled; end
    def ssr_enabled=(v); @ssr_enabled = false; end
    def ssr_url=(v); nil; end
    def parent_controller=(v); nil; end
    def flash_keys=(v); nil; end
    def xsrf_cookie_refresh=(v); nil; end
  end

  CONFIGURATION = Configuration.new

  #: () -> InertiaRails::Configuration
  def self.configuration
    CONFIGURATION
  end

  def self.configure
    yield CONFIGURATION
    nil
  end

  # Props a controller builds with the namespace's helpers:
  #   render inertia: "Users", props: { users: InertiaRails.optional { User.all } }
  def self.optional(&block)
    Rusp::InertiaProp.new(0, nil, block)
  end

  def self.lazy(&block)
    Rusp::InertiaProp.new(0, nil, block)
  end

  def self.always(value = nil, &block)
    Rusp::InertiaProp.new(1, value, block)
  end
end
