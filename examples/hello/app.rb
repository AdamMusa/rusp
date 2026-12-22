# The benchmark app: the same three endpoints every server in bench/ serves.
#   bin/facet build examples/hello/app.rb -o build/hello
require_relative "../../lib/facet"

class ApplicationController < Facet::Controller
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

Facet.routes do
  root "pages#hello"
  get "/json", to: "pages#json"
  resources :users, only: [:show]
end

Facet.run
