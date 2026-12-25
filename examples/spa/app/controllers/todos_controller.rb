class TodosController < ApplicationController
  before_action :require_login

  def create
    todo = Todo.new(title: params[:title].to_s)
    if todo.save
      redirect_to "/dashboard"
    else
      inertia_errors(todo.errors)
      redirect_to "/dashboard"
    end
  end

  def destroy
    Todo.find(params[:id]).destroy
    redirect_to "/dashboard" # a 303 for Inertia's DELETE
  end
end
