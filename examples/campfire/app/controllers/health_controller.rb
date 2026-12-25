# GET /up: a green page while the app is running.
class HealthController < Rusp::Controller
  UP = "<!DOCTYPE html><html><body style=\"background-color: green\"></body></html>"

  def show
    render html: UP
  end
end
