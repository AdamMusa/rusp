# The benchmark app: the same three endpoints every server in bench/ serves.
#   bin/rusp build examples/hello/app.rb -o build/hello
require_relative "../../lib/rusp"

class ApplicationController < Rusp::Controller
end

class PagesController < ApplicationController
  def hello
    render plain: "Hello, World!"
  end

  def json
    render json: { message: "Hello, World!" }
  end
end

class UsersController < ApplicationController
  def show
    id = params[:id]
    render json: { id: id, name: "User #{id}" }
  end
end

Rusp.routes do
  root "pages#hello"
  get "/json", to: "pages#json"
  resources :users, only: [:show]
end

Rusp.run
