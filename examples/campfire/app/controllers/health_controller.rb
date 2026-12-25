# Rails' /up (Rails::HealthController).
class HealthController < Rusp::Controller
  UP = "<!DOCTYPE html><html><body style=\"background-color: green\"></body></html>"

  def show
    render html: UP
  end
end
