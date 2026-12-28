require "zeitwerk"

loader = Zeitwerk::Loader.for_gem
loader.ignore("#{__dir__}/zeity/tasks")
loader.inflector.inflect("api" => "API")
loader.setup

module Zeity
  def self.hello
    "#{Shapes::Square.new(3).describe} #{API.name}"
  end
end
