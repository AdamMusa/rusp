require "active_support"

module Logsub
  @seen = []

  class << self
    attr_reader :seen
  end

  ActiveSupport::Notifications.subscribe("process_action.action_controller") do |name, started, finished, _id, payload|
    Logsub.seen << "#{name} #{payload[:controller]}##{payload[:action]} #{payload[:status]} #{finished >= started}"
  end

  ActiveSupport::Notifications.subscribe(/\.active_record\z/) do |event|
    Logsub.seen << "#{event.name} #{event.payload[:name]} #{event.duration >= 0}"
  end
end
