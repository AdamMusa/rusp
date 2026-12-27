# The controller API third-party gems call, provided by Rusp (see
# active_support.rb beside this file): ActionController::Base is
# Rusp::Controller, and the names gems reach through it.
require_relative "rails"

module Rusp
  class Controller
    # helper_method :current_policy / helper MyGem::Helper: a view renders
    # with the controller as its context, so the controller's methods are
    # already the view's (nothing to declare).
    def self.helper_method(*names)
      nil
    end

    def self.helper(*mods)
      nil
    end
  end
end

module ActionController
  # ActionController::Renderers.add :name do |obj, options| ... end: kept;
  # a gem's renderer is called by the gem's own controller methods.
  module Renderers
    RENDERERS = {} #: Hash[Symbol, Proc]

    def self.add(key, &block)
      RENDERERS[key] = block
      nil
    end

    def self.remove(key)
      RENDERERS.delete(key)
      nil
    end
  end

  class Parameters < Hash
  end

  class RoutingError < StandardError
  end

  class BadRequest < StandardError
  end
end

module ActionDispatch
  class IllegalStateError < StandardError
  end
end

module AbstractController
end
