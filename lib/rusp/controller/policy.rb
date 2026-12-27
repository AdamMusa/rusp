# Authorization: policies and gates.
#
#   # app/policies/post_policy.rb
#   class PostPolicy < Rusp::Policy
#     def update?
#       !user.nil? && (user.id == record.user_id || user.admin?)
#     end
#   end
#
#   class PostsController < ApplicationController
#     verify_authorized except: [:index]       # after_action: forgot to authorize -> error
#     def update
#       @post = Post.find(params[:id])
#       authorize @post                        # PostPolicy#update? (from the action)
#       authorize @post, :publish?             # an explicit query
#     end
#   end
#
#   <% if policy(@post).update? %> ... <% end %>     (views)
#   <% if allowed_to?(:update?, @post) %> ... <% end %>
#
# Replacing the layer: these are plain methods of Rusp::Controller, so a
# module that defines its own authorize / policy_scope / policy (another
# authorization library, included in ApplicationController) takes their
# place for the whole app (docs/modules.md).
#
#   Rusp.gate(:admin) { |user| !user.nil? && user.admin? }
#   allowed?(:admin) / denied?(:admin) / authorize_gate(:admin)
#
# A denial raises Rusp::NotAuthorized, a Forbidden: 403, as JSON for API
# clients. The user is `current_user` (override `authorization_user`).
#
# No reflection at run time: `rusp build` writes build/services.rb with
# each policy's `rusp_query` (a `case` over its public `...?` methods)
# and Rusp.rusp_policy_for (model class -> policy class), from
# app/policies.
module Rusp
  class NotAuthorized < Forbidden
    attr_reader :query, :record_name

    def initialize(query, record_name)
      @query = query
      @record_name = record_name
      super("not allowed to #{query} this #{record_name}")
    end
  end

  class AuthorizationNotPerformed < Error; end

  # [policy class name, [query, ...]] as written by `rusp build`.
  POLICY_ACTIONS = {}
  GATES = {}

  class Policy
    attr_reader :user, :record

    def initialize(user, record)
      @user = user
      @record = record
    end

    def self.policy_actions(*names)
      list = (POLICY_ACTIONS[name.to_s] ||= [])
      names.each { |n| list << n.to_s unless list.include?(n.to_s) }
      list
    end

    def index?;   false; end
    def show?;    false; end
    def create?;  false; end
    def new?;     create?; end
    def update?;  false; end
    def edit?;    update?; end
    def destroy?; false; end

    # policy_scope(Post): override to narrow a relation.
    def resolve(scope)
      scope
    end

    # Query by name. Subclasses get a generated override (a `case` over
    # their own `...?` methods, falling back to `super`).
    def rusp_query(q)
      case q
      when "index?" then index?
      when "show?" then show?
      when "create?" then create?
      when "new?" then new?
      when "update?" then update?
      when "edit?" then edit?
      when "destroy?" then destroy?
      else raise Error, "#{self.class.name} has no query #{q} (public methods ending in ? are queries)"
      end
    end
  end

  # Record (or class, or symbol for headless policies) -> its policy.
  # `rusp build` overrides this with the app's table.
  def self.rusp_policy_for(user, record)
    nil
  end

  def self.policy_for(user, record)
    p = rusp_policy_for(user, record)
    raise Error, "no policy for #{record.class.name} (app/policies/<model>_policy.rb)" if p.nil?
    p
  end

  # Rusp.gate(:admin) { |user| ... } / Rusp.gate(:edit) { |user, record| ... }
  def self.gate(name, &block)
    GATES[name.to_s] = block
  end

  def self.allows?(name, user, record = nil)
    g = GATES[name.to_s]
    raise Error, "no gate named #{name}" if g.nil?
    g.call(user, record) ? true : false
  end

  class Controller
    def current_user
      nil
    end

    # Who policies and gates see. Override to use, e.g., token_owner.
    def authorization_user
      current_user
    end

    # authorize @post / authorize @post, :publish? / authorize Post, :create?
    def authorize(record, query = nil)
      q = query.nil? ? Rusp.query_for_action(action_name.to_s) : query.to_s
      @rusp_authorized = true
      pol = policy(record)
      raise NotAuthorized.new(q, Rusp.policy_record_name(record)) unless pol.rusp_query(q)
      record
    end

    def policy(record)
      cache = @rusp_policies
      if cache.nil?
        cache = []
        @rusp_policies = cache
      end
      cache.each { |pair| return pair[1] if pair[0].equal?(record) }
      pol = Rusp.policy_for(authorization_user, record)
      cache << [record, pol]
      pol
    end

    def policy_scope(scope)
      @rusp_policy_scoped = true
      policy(scope).resolve(scope.all)
    end

    def allowed?(gate, record = nil)
      Rusp.allows?(gate, authorization_user, record)
    end

    def denied?(gate, record = nil)
      !allowed?(gate, record)
    end

    def authorize_gate(gate, record = nil)
      @rusp_authorized = true
      raise NotAuthorized.new(gate.to_s, record.nil? ? "action" : Rusp.policy_record_name(record)) unless allowed?(gate, record)
      true
    end

    # allowed_to?(:update?, @post): the policy's answer, without raising
    # (for showing or hiding a link; views too).
    def allowed_to?(query, record)
      policy(record).rusp_query(query.to_s) ? true : false
    end

    def skip_authorization
      @rusp_authorized = true
    end

    def authorized?
      @rusp_authorized == true
    end

    def verify_authorized
      raise AuthorizationNotPerformed, "#{self.class.name}##{action_name} did not call authorize" unless @rusp_authorized == true
    end

    # verify_authorized except: [:index]   (an after_action)
    def self.verify_authorized(only: nil, except: nil)
      after_action :verify_authorized, only: only, except: except
    end

    # The dispatch of the callback the macro above declares (see
    # Controller.rusp_framework_callback_id).
    def self.rusp_framework_callback_id(name)
      name == "verify_authorized" ? 1_000_000 : -1
    end

    def rusp_framework_callback(id)
      if id == 1_000_000
        verify_authorized
      else
        rusp_no_callback(id)
      end
    end
  end

  # "update" -> "update?"; actions without a policy method of their own
  # map by convention (new -> new?, which defaults to create?).
  def self.query_for_action(action)
    action + "?"
  end

  def self.policy_record_name(record)
    return record.to_s if record.is_a?(Symbol)
    return record.name.to_s if record.is_a?(Class)
    record.class.name.to_s
  end
end
