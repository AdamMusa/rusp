# Zeitwerk's loader API, provided by Rusp for the gems that set one up:
#
#   loader = Zeitwerk::Loader.for_gem
#   loader.ignore("#{__dir__}/tasks")
#   loader.inflector.inflect("cli" => "CLI")
#   loader.setup
#
# A compiled program loads nothing at run time: `rusp build` reads the
# loader's setup from the gem's source and compiles the gem with its
# `setup` line requiring every file the loader manages, in an order that
# defines superclasses and mixed-in modules first (cli/lowering.rb). These
# methods are what the rest of the gem still calls; they do nothing.
module Zeitwerk
  VERSION = "2.7.0"

  class Error < StandardError
  end

  class NameError < ::NameError
  end

  class Inflector
    def inflect(overrides)
      nil
    end

    def camelize(basename, abspath = nil)
      basename.to_s.split("_").map { |w| w.capitalize }.join
    end
  end

  class GemInflector < Inflector
  end

  class Loader
    def self.for_gem(warn_on_extra_files: true)
      new
    end

    def self.for_gem_extension(namespace)
      new
    end

    def self.eager_load_all
      nil
    end

    attr_accessor :tag

    def initialize
      @inflector = Inflector.new
      @tag = ""
    end

    def inflector
      @inflector
    end

    def inflector=(i)
      @inflector = i
    end

    def push_dir(dir, namespace: Object)
      nil
    end

    def ignore(*paths)
      nil
    end

    def collapse(*paths)
      nil
    end

    def do_not_eager_load(*paths)
      nil
    end

    def enable_reloading
      nil
    end

    def setup
      nil
    end

    def eager_load(force: false)
      nil
    end

    def eager_load_dir(dir)
      nil
    end

    def reload
      nil
    end

    def unload
      nil
    end

    def log!
      nil
    end

    def on_load(cpath = nil, &block)
      nil
    end

    def on_setup(&block)
      nil
    end
  end
end
