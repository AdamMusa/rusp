class ProjectsController < ApplicationController
  def show
    render plain: "project #{params[:id]}"
  end

  def by_slug
    render plain: "project slug #{params[:slug]}"
  end
end
