module Api
end

class Api::ProjectsController < ApplicationController
  skip_forgery_protection
  before_action :authenticate_token!, except: [:index, :show]
  before_action :set_project, only: [:show, :update, :destroy]

  def index
    render json: Project.order(:id).as_json
  end

  def show
    render json: @project.as_json
  end

  def create
    project = Project.new(project_params)
    if project.save
      render json: project.as_json, status: :created
    else
      render json: { errors: project.errors.to_h }, status: :unprocessable_entity
    end
  end

  def update
    if @project.update(project_params)
      render json: @project.as_json
    else
      render json: { errors: @project.errors.to_h }, status: :unprocessable_entity
    end
  end

  def destroy
    @project.destroy
    head :no_content
  end

  private

  def set_project
    @project = Project.find(params[:id])
  end

  def project_params
    params.require(:project).permit(:name, :budget, :active)
  end

  # This example's own token check (apps usually use Facet's API tokens).
  def authenticate_token!
    head :unauthorized unless request["authorization"].to_s == "Bearer platform-token"
  end
end
