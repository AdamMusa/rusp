# More generators, for the app classes Facet has besides models,
# controllers, mailers and jobs (Rails' `generate`, Laravel's `make:*`,
# Phoenix's `phx.gen.*`):
#
#   facet generate resource Product name:string     model + migration + controller + `resources` route (Rails)
#   facet generate policy Product                   app/policies (Pundit / Laravel policies)
#   facet generate notification OrderShipped        app/notifications (Laravel notifications)
#   facet generate listener SendReceipt order.placed  app/listeners (Laravel listeners)
#   facet generate middleware RequestStamp          app/middleware + Facet.use in config/app.rb
#   facet generate component Card title tone        app/components (ViewComponent / Blade components)
#   facet generate live Counter                     app/live (LiveView / Livewire)
#   facet generate serializer Product id name       app/resources (Laravel API resources)
#   facet generate validator Email                  app/validators (EachValidator)
#   facet generate integration_test Checkout        test/integration
#   facet generate system_test Checkout             test/system
#
# `facet destroy KIND NAME` removes what each wrote.
module FacetCLI
  GEN_KINDS = %w[resource policy notification listener middleware component live serializer validator
                 integration_test system_test]

  #: (String, String, Array[String]) -> bool
  def self.gen_more(kind, name, rest)
    case kind
    when "resource" then gen_resource(name, parse_fields(rest))
    when "policy" then gen_policy(name)
    when "notification" then gen_notification(name)
    when "listener" then gen_listener(name, rest)
    when "middleware" then gen_middleware(name)
    when "component" then gen_component(name, rest)
    when "live" then gen_live(name)
    when "serializer" then gen_serializer(name, rest)
    when "validator" then gen_validator(name)
    when "integration_test" then gen_integration_test(name)
    when "system_test" then gen_system_test(name)
    else return false
    end
    true
  end

  #: (String, String) -> bool
  def self.destroy_more(kind, name)
    case kind
    when "resource"
      destroy("model", name, [""].first(0))
      plural = pluralize(underscore(name))
      remove("app/controllers/#{plural}_controller.rb")
      remove("test/integration/#{plural}_test.rb")
      remove_route("  resources :#{plural}\n")
    when "policy"
      base = underscore(name).delete_suffix("_policy")
      remove("app/policies/#{base}_policy.rb")
      remove("test/policies/#{base}_policy_test.rb")
    when "notification"
      remove("app/notifications/#{underscore(name)}.rb")
    when "listener"
      remove("app/listeners/#{underscore(name)}.rb")
    when "middleware"
      base = underscore(name)
      remove("app/middleware/#{base}.rb")
      line = "Facet.use #{camelize(base)}.new\n"
      if File.exist?("config/app.rb") && File.read("config/app.rb").include?(line)
        File.write("config/app.rb", File.read("config/app.rb").sub(line, ""))
        say "      remove  #{line.strip} (config/app.rb)"
      end
    when "component"
      base = underscore(name).delete_suffix("_component")
      remove("app/components/#{base}_component.rb")
      remove("app/components/#{base}_component.html.erb")
    when "live"
      base = underscore(name).delete_suffix("_live")
      remove("app/live/#{base}_live.rb")
      remove("app/live/#{base}_live.html.erb")
    when "serializer"
      base = underscore(name).delete_suffix("_resource")
      remove("app/resources/#{base}_resource.rb")
    when "validator"
      base = underscore(name).delete_suffix("_validator")
      remove("app/validators/#{base}_validator.rb")
    when "integration_test"
      remove("test/integration/#{underscore(name).delete_suffix("_test")}_test.rb")
    when "system_test"
      remove("test/system/#{underscore(name).delete_suffix("_test")}_test.rb")
    else
      return false
    end
    true
  end

  # Rails' `generate resource`: the model and its migration, an empty
  # controller, the `resources` route (scaffold without the views).
  def self.gen_resource(name, fields)
    gen_model(name, fields)
    plural = pluralize(underscore(name))
    cls = camelize(plural) + "Controller"
    write("app/controllers/#{plural}_controller.rb", "class #{cls} < ApplicationController\nend\n")
    add_route("  resources :#{plural}\n")
  end

  def self.gen_policy(name)
    base = underscore(name).delete_suffix("_policy")
    cls = camelize(base) + "Policy"
    model = camelize(base)
    unless File.exist?("app/policies/application_policy.rb")
      write("app/policies/application_policy.rb", <<~RUBY)
        # Everything is refused unless a policy allows it.
        class ApplicationPolicy < Facet::Policy
          def index?;   false; end
          def show?;    false; end
          def create?;  false; end
          def new?;     create?; end
          def update?;  false; end
          def edit?;    update?; end
          def destroy?; false; end
        end
      RUBY
    end
    write("app/policies/#{base}_policy.rb", <<~RUBY)
      # authorize @#{base} (in #{pluralize(base).capitalize}Controller) calls the query named after
      # the action; `user` is current_user, `record` the #{model}.
      class #{cls} < ApplicationPolicy
        def index?
          true
        end

        def show?
          true
        end

        def create?
          !user.nil?
        end

        def update?
          !user.nil?
        end

        def destroy?
          !user.nil?
        end
      end
    RUBY
    write("test/policies/#{base}_policy_test.rb", <<~RUBY)
      class #{cls}Test < Facet::TestCase
        def test_anyone_may_read
          assert #{cls}.new(nil, nil).show?
        end

        def test_writing_needs_a_user
          refute #{cls}.new(nil, nil).update?
        end
      end
    RUBY
    src = File.exist?("app/controllers/application_controller.rb") ? File.read("app/controllers/application_controller.rb") : ""
    say "        note  policies ask `current_user` (facet generate authentication defines it)" unless src.include?("current_user")
  end

  def self.gen_notification(name)
    base = underscore(name)
    cls = camelize(base)
    write("app/notifications/#{base}.rb", <<~RUBY)
      # user.notify(#{cls}.new(record)) -- or #{cls}.new(record).deliver_to(users)
      class #{cls} < Facet::Notification
        def initialize(record)
          @record = record
        end

        # :database, :mail, :broadcast, :webhook, :slack, or your own channels
        def via
          [:database]
        end

        # stored as JSON in the notifications table; read with user.notifications
        def to_database
          { "id" => @record.id }
        end
      end
    RUBY
  end

  def self.gen_listener(name, rest)
    base = underscore(name)
    cls = camelize(base)
    event = rest.first.to_s
    event = base.tr("_", ".") if event.empty?
    write("app/listeners/#{base}.rb", <<~RUBY)
      # Runs for every Facet.events.emit(#{event.dump}, ...) -- add `queued: true` to run it in the job runner.
      class #{cls} < Facet::Listener
        listen #{event.dump}

        def handle(event)
          # event[:key], event.name, event.payload
        end
      end
    RUBY
  end

  def self.gen_middleware(name)
    base = underscore(name)
    cls = camelize(base)
    write("app/middleware/#{base}.rb", <<~RUBY)
      # Sees every request before routing and every response after it.
      class #{cls} < Facet::Middleware
        # nil: go on; a Response: answer with it (respond(403, "No"))
        def before(request)
          nil
        end

        # change the response in place
        def after(request, response)
          nil
        end
      end
    RUBY
    line = "Facet.use #{cls}.new\n"
    src = File.exist?("config/app.rb") ? File.read("config/app.rb") : ""
    unless src.include?(line)
      File.write("config/app.rb", src + (src.empty? || src.end_with?("\n") ? "" : "\n") + line)
      say "      append  #{line.strip} (config/app.rb)"
    end
  end

  def self.gen_component(name, rest)
    base = underscore(name).delete_suffix("_component")
    cls = camelize(base) + "Component"
    params = rest.map { |a| a.split(":").first.to_s }.reject(&:empty?)
    sig = params.map { |p| "#{p}:" }.join(", ")
    assigns = params.map { |p| "    @#{p} = #{p}\n" }.join
    write("app/components/#{base}_component.rb", <<~RUBY)
      # <%= render #{cls}.new(#{params.map { |p| "#{p}: ..." }.join(", ")}) do %> ... <% end %>
      class #{cls} < Facet::Component
        def initialize(#{sig})
      #{assigns}  end
      end
    RUBY
    body = params.map { |p| "  <%= @#{p} %>\n" }.join
    write("app/components/#{base}_component.html.erb", "<div class=\"#{base.tr("_", "-")}\">\n#{body}  <%= yield %>\n</div>\n")
  end

  def self.gen_live(name)
    base = underscore(name).delete_suffix("_live")
    cls = camelize(base) + "Live"
    write("app/live/#{base}_live.rb", <<~RUBY)
      # <%= live_render #{cls} %> in a view; public methods are events (facet-click="inc").
      class #{cls} < Facet::Live
        def mount(params)
          @count = 0
        end

        def inc
          @count += 1
        end
      end
    RUBY
    write("app/live/#{base}_live.html.erb", "<div class=\"#{base.tr("_", "-")}\">\n  <output><%= @count %></output>\n  <button facet-click=\"inc\">+</button>\n</div>\n")
  end

  def self.gen_serializer(name, rest)
    base = underscore(name).delete_suffix("_resource")
    cls = camelize(base) + "Resource"
    attrs = rest.map { |a| ":" + a.split(":").first.to_s }.reject { |a| a == ":" }
    attrs = [":id"] if attrs.empty?
    write("app/resources/#{base}_resource.rb", <<~RUBY)
      # render json: #{cls}.new(@#{base}) / #{cls}.collection(@#{pluralize(base)})
      class #{cls} < Facet::Resource
        attributes #{attrs.join(", ")}
      end
    RUBY
  end

  def self.gen_validator(name)
    base = underscore(name).delete_suffix("_validator")
    cls = camelize(base) + "Validator"
    write("app/validators/#{base}_validator.rb", <<~RUBY)
      # validates :field, #{base}: true
      class #{cls} < ActiveModel::EachValidator
        def validate_each(record, attribute, value)
          record.errors.add(attribute, "is not valid") if value.to_s.strip.empty?
        end
      end
    RUBY
  end

  def self.gen_integration_test(name)
    base = underscore(name).delete_suffix("_test")
    cls = camelize(base) + "Test"
    write("test/integration/#{base}_test.rb", <<~RUBY)
      class #{cls} < Facet::IntegrationTest
        def test_home
          get "/"
          assert_response :success
        end
      end
    RUBY
  end

  def self.gen_system_test(name)
    base = underscore(name).delete_suffix("_test")
    cls = camelize(base) + "Test"
    write("test/system/#{base}_test.rb", <<~RUBY)
      class #{cls} < Facet::SystemTest
        def test_visiting_the_home_page
          visit "/"
          assert_current_path "/"
        end
      end
    RUBY
  end
end
