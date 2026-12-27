# More generators, for the app classes Rusp has besides models,
# controllers, mailers and jobs:
#
#   rusp generate resource Product name:string     model + migration + controller + `resources` route
#   rusp generate policy Product                   app/policies (policies and gates)
#   rusp generate notification OrderShipped        app/notifications
#   rusp generate listener SendReceipt order.placed  app/listeners (event listeners)
#   rusp generate middleware RequestStamp          app/middleware + Rusp.use in config/app.rb
#   rusp generate component Card title tone        app/components (class components)
#   rusp generate live Counter                     app/live (Rusp::Live components)
#   rusp generate serializer Product id name       app/resources (API resources)
#   rusp generate validator Email                  app/validators (EachValidator)
#   rusp generate integration_test Checkout        test/integration
#   rusp generate system_test Checkout             test/system
#
# `rusp destroy KIND NAME` removes what each wrote.
module RuspCLI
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
    else return gen_extra(kind, name, rest) # helper, mailbox, scaffold_controller, script, stimulus (cli/commands.rb)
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
      line = "Rusp.use #{camelize(base)}.new\n"
      if File.exist?(app_config_file) && File.read(app_config_file).include?(line)
        File.write(app_config_file, File.read(app_config_file).sub(line, ""))
        say "      remove  #{line.strip} (#{app_config_file})"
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
      return destroy_extra(kind, name) # cli/commands.rb
    end
    true
  end

  # `generate resource`: the model and its migration, an empty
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
        class ApplicationPolicy < Rusp::Policy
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
      class #{cls}Test < Rusp::TestCase
        def test_anyone_may_read
          assert #{cls}.new(nil, nil).show?
        end

        def test_writing_needs_a_user
          refute #{cls}.new(nil, nil).update?
        end
      end
    RUBY
    src = File.exist?("app/controllers/application_controller.rb") ? File.read("app/controllers/application_controller.rb") : ""
    say "        note  policies ask `current_user` (rusp generate authentication defines it)" unless src.include?("current_user")
  end

  def self.gen_notification(name)
    base = underscore(name)
    cls = camelize(base)
    write("app/notifications/#{base}.rb", <<~RUBY)
      # user.notify(#{cls}.new(record)) -- or #{cls}.new(record).deliver_to(users)
      class #{cls} < Rusp::Notification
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
      # Runs for every Rusp.events.emit(#{event.dump}, ...) -- add `queued: true` to run it in the job runner.
      class #{cls} < Rusp::Listener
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
      class #{cls} < Rusp::Middleware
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
    line = "Rusp.use #{cls}.new\n"
    src = File.exist?(app_config_file) ? File.read(app_config_file) : ""
    unless src.include?(line)
      File.write(app_config_file, src + (src.empty? || src.end_with?("\n") ? "" : "\n") + line)
      say "      append  #{line.strip} (#{app_config_file})"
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
      class #{cls} < Rusp::Component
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
      # <%= live_render #{cls} %> in a view; public methods are events (rusp-click="inc").
      class #{cls} < Rusp::Live
        def mount(params)
          @count = 0
        end

        def inc
          @count += 1
        end
      end
    RUBY
    write("app/live/#{base}_live.html.erb", "<div class=\"#{base.tr("_", "-")}\">\n  <output><%= @count %></output>\n  <button rusp-click=\"inc\">+</button>\n</div>\n")
  end

  def self.gen_serializer(name, rest)
    base = underscore(name).delete_suffix("_resource")
    cls = camelize(base) + "Resource"
    attrs = rest.map { |a| ":" + a.split(":").first.to_s }.reject { |a| a == ":" }
    attrs = [":id"] if attrs.empty?
    write("app/resources/#{base}_resource.rb", <<~RUBY)
      # render json: #{cls}.new(@#{base}) / #{cls}.collection(@#{pluralize(base)})
      class #{cls} < Rusp::Resource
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

  # The page a generated request test starts from: / once the routes have
  # a root, else the health check (a new app's / is the development-only
  # welcome page, so tests answer 404 there).
  #: () -> String
  def self.gen_test_start_path
    routes = File.exist?("config/routes.rb") ? File.read("config/routes.rb") : ""
    routes.match?(/^\s*(root\b|get\s+["']\/["'])/) ? "/" : "/up"
  end

  def self.gen_integration_test(name)
    base = underscore(name).delete_suffix("_test")
    cls = camelize(base) + "Test"
    path = gen_test_start_path
    write("test/integration/#{base}_test.rb", <<~RUBY)
      class #{cls} < Rusp::IntegrationTest
        def test_#{path == "/" ? "home" : "health_check"}
          get "#{path}"
          assert_response :success
        end
      end
    RUBY
  end

  def self.gen_system_test(name)
    base = underscore(name).delete_suffix("_test")
    cls = camelize(base) + "Test"
    path = gen_test_start_path
    write("test/system/#{base}_test.rb", <<~RUBY)
      class #{cls} < Rusp::SystemTest
        def test_visiting_the_#{path == "/" ? "home_page" : "health_check"}
          visit "#{path}"
          assert_current_path "#{path}"
        end
      end
    RUBY
  end
end
