module Api
end

class Api::ProjectCardsController < ApplicationController
  # GET /api/project_cards?page=1 -> a page of ProjectResource, with meta
  def index
    page = Project.order(:id).page(params[:page]).per(2)
    render json: ProjectResource.collection(page, meta: page.pagination)
  end

  # GET /api/project_cards/:id (?admin=1 for AdminProjectResource, ?wrap=1 for {"project": ...})
  def show
    p = Project.find(params[:id])
    if params[:admin].to_s == "1"
      render json: AdminProjectResource.new(p)
    elsif params[:wrap].to_s == "1"
      render json: ProjectResource.new(p, wrap: "project")
    else
      render json: ProjectResource.new(p)
    end
  end
end
