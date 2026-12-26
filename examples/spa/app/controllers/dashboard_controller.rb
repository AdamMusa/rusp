class DashboardController < ApplicationController
  before_action :require_login

  def show
    render inertia: "Dashboard", props: {
      todos: Todo.order(:id).map { |t| { id: t.id, title: t.title } },
      # evaluated only when sent (not on a partial reload that leaves it out)
      stats: -> { { count: Todo.count, at: Time.now.utc.strftime("%H:%M:%S") } },
      # sent only when a partial reload asks for it
      report: inertia_optional { "expensive report" }
    }
  end
end
