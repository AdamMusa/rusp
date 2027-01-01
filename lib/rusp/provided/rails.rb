# The application and engine API third-party gems call, provided by Rusp
# (see active_support.rb beside this file for how a gem reaches it).
#
#   class MyGem::Railtie < Rails::Railtie        # or Rails::Engine
#     config.my_gem = ActiveSupport::OrderedOptions.new
#     initializer "my_gem.setup" do |app|        # kept; run by Rails.rusp_boot
#       ActiveSupport.on_load(:action_controller) { helper MyGem::Helper }
#     end
#     config.after_initialize { ... }             # run after the initializers
#     rake_tasks { ... }                          # (no rake in a compiled app: ignored)
#   end
#
# Rails.rusp_boot is called once by the program `rusp build` generates,
# after the gems are loaded: it runs each initializer block in declaration
# order, then the load hooks of each name on the class the name stands for
# (ActiveSupport.on_load), then the after_initialize blocks.
require "pathname"
require_relative "active_support"

module Rails
  module VERSION
    MAJOR = 8
    MINOR = 1
    TINY = 0
    PRE = nil
    STRING = "8.1.0"
  end

  def self.version
    VERSION::STRING
  end

  def self.gem_version
    VERSION::STRING
  end

  # Rails.configuration and a Railtie's config: settings read and written
  # by method, and config.after_initialize { } kept for Rails.rusp_boot.
  class Configuration < ActiveSupport::OrderedOptions
    def middleware
      MIDDLEWARE
    end

    def after_initialize(&block)
      AFTER_INITIALIZE << block
      nil
    end

    def before_initialize(&block)
      INITIALIZERS << block
      nil
    end

    def to_prepare(&block)
      AFTER_INITIALIZE << block
      nil
    end
  end

  INITIALIZERS = [] #: Array[Proc]
  AFTER_INITIALIZE = [] #: Array[Proc]
  CONFIGURATION = Configuration.new
  $rusp_rails_booted = false

  def self.configuration
    CONFIGURATION
  end

  # config.middleware / app.middleware: the registrations are read from
  # the source by rusp build (cli/rack.rb builds the chain); at run time
  # they record nothing.
  class MiddlewareStack
    def use(*args, &block) = nil
    def unshift(*args, &block) = nil
    def insert_before(*args, &block) = nil
    def insert_after(*args, &block) = nil
    def insert(*args, &block) = nil
    def delete(*args) = nil
    def swap(*args, &block) = nil
  end

  MIDDLEWARE = MiddlewareStack.new

  # What Rails.application answers a gem: its config, env and root.
  class App
    def config
      CONFIGURATION
    end

    def middleware
      MIDDLEWARE
    end

    def env
      Rusp.env
    end

    def root
      Root.new
    end
  end

  # The app's directory (the working directory the binary runs in), as
  # the Pathname gems expect (Rails.root.join("app/policies").directory?).
  class Root
    def join(*parts)
      Pathname.new(File.join(Dir.pwd, *parts.map { |p| p.to_s }))
    end

    def to_s
      Dir.pwd
    end

    def to_path
      Dir.pwd
    end
  end

  # rails stats directories a gem registers: nothing to list in a compiled app.
  module CodeStatistics
    def self.register_directory(label, path, test_directory: false)
      nil
    end
  end

  def self.application
    App.new
  end

  # Rails.autoloaders: the build resolves a gem's loader into requires
  # (cli/lowering.rb), so at run time there is nothing left to load or skip.
  class Autoloader
    def do_not_eager_load(*paths) = nil
    def ignore(*paths) = nil
    def collapse(*paths) = nil
    def eager_load_dir(*paths) = nil
    def push_dir(*args) = nil
  end

  class Autoloaders
    MAIN = Autoloader.new

    def zeitwerk_enabled? = true
    def main = MAIN
    def once = MAIN

    def each
      yield MAIN
      nil
    end
  end

  AUTOLOADERS = Autoloaders.new

  def self.autoloaders
    AUTOLOADERS
  end

  def self.env
    Rusp.env
  end

  def self.root
    Root.new
  end

  def self.logger
    Rusp.logger
  end

  def self.cache
    nil
  end

  def self.error
    ErrorReporter.new
  end

  # Rails.error.report(e) / handle { }: logged.
  class ErrorReporter
    def report(error, handled: true, severity: :error, context: {}, source: nil)
      Rusp.logger.error("#{error.class}: #{error.message}")
      nil
    end

    def handle(*classes, **opts)
      yield
    rescue => e
      report(e)
      nil
    end

    def record(*classes, **opts)
      yield
    rescue => e
      report(e)
      raise e
    end
  end

  class Railtie
    def self.initializer(name, opts = {}, &block)
      INITIALIZERS << block
      nil
    end

    def self.config
      CONFIGURATION
    end

    def self.railtie_name(name = nil)
      name.to_s
    end

    def self.rake_tasks(&block)
      nil
    end

    def self.generators(&block)
      nil
    end

    def self.console(&block)
      nil
    end

    def self.runner(&block)
      nil
    end

    def self.server(&block)
      nil
    end

    def self.isolate_namespace(mod)
      nil
    end

    def self.paths
      CONFIGURATION
    end

    def self.root
      Root.new
    end

    def self.instance
      new
    end

    def config
      CONFIGURATION
    end
  end

  class Engine < Railtie
    def self.routes(&block)
      nil
    end

    def self.engine_name(name = nil)
      name.to_s
    end
  end

  # Runs the gems' initializers, load hooks and after_initialize blocks
  # (once; the generated program calls it after the gems are loaded).
  # The controller callbacks a gem's concern declares on the controller
  # base (through a load hook or an include the build placed) are the
  # app's: they apply to its controllers (the chains of the app's classes
  # on the base, `roots`), whose dispatch the build generated with the
  # gem's methods, not to the framework's own controllers. Marked before
  # the boot lines, moved after, each where it was declared.
  def self.rusp_callbacks_mark
    $rusp_rails_cb_mark = Rusp::CALLBACKS.size
    $rusp_rails_rescue_mark = Rusp::RESCUE_RULES.size
    nil
  end

  def self.rusp_callbacks_to_app(roots)
    list = Rusp::CALLBACKS
    out = list.first(0)
    list.each_with_index do |cb, i|
      if i < $rusp_rails_cb_mark || cb.owner != "Rusp::Controller"
        out << cb
        next
      end
      roots.each do |r|
        c = Rusp::Callback.new(r, cb.kind, cb.name, cb.only, cb.except)
        c.prepend = cb.prepend
        out << c
      end
    end
    list.clear
    out.each { |cb| list << cb }
    # (the same for their rescue_from rules: the handler is a method of the
    # gem's module, which the app's controllers have)
    rules = Rusp::RESCUE_RULES
    kept = rules.first(0)
    rules.each_with_index do |r, i|
      if i < $rusp_rails_rescue_mark || r.owner != "Rusp::Controller"
        kept << r
        next
      end
      roots.each { |root| kept << Rusp::RescueRule.new(root, r.klass, r.handler) }
    end
    rules.clear
    kept.each { |r| rules << r }
    nil
  end

  def self.rusp_boot
    return nil if $rusp_rails_booted
    $rusp_rails_booted = true
    app = App.new
    INITIALIZERS.each { |b| b.call(app) }
    hooks = ActiveSupport::LOAD_HOOKS
    hooks[:action_controller]&.each { |b| ::ActionController::Base.instance_exec(&b) }
    hooks[:action_controller_base]&.each { |b| ::ActionController::Base.instance_exec(&b) }
    hooks[:action_controller_api]&.each { |b| ::ActionController::Base.instance_exec(&b) }
    hooks[:action_view]&.each { |b| ::ActionView::Base.instance_exec(&b) } if defined?(::ActionView::Base)
    hooks[:active_record]&.each { |b| ::ActiveRecord::Base.instance_exec(&b) } if defined?(::ActiveRecord::Base)
    hooks[:active_job]&.each { |b| ::ActiveJob::Base.instance_exec(&b) } if defined?(::ActiveJob::Base)
    hooks[:action_mailer]&.each { |b| ::ActionMailer::Base.instance_exec(&b) } if defined?(::ActionMailer::Base)
    hooks[:before_initialize]&.each { |b| b.call(app) }
    hooks[:after_initialize]&.each { |b| b.call(app) }
    AFTER_INITIALIZE.each { |b| b.call(app) }
    nil
  end
end

$rusp_rails_cb_mark = 0
$rusp_rails_rescue_mark = 0

require_relative "action_controller"
