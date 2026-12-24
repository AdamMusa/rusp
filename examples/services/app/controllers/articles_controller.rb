# Rich text: the editor in a form, sanitized storage, rendering.
class ArticlesController < ApplicationController
  def new
    @article = Article.new(content: "<p>Start <strong>here</strong></p>")
  end

  def create
    a = Article.create!(params.require(:article).permit(:title, :content))
    redirect_to "/articles/#{a.id}"
  end

  def show
    @article = Article.find(params[:id])
    respond_to do |format|
      format.html
      format.json { render json: { "content" => @article.content.to_s } }
    end
  end
end
