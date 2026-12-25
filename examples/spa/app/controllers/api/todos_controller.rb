module Api
  class TodosController < Facet::Controller
    def index
      render json: Todo.order(:id).map { |t| { id: t.id, title: t.title } }
    end

    def show
      t = Todo.find(params[:id])
      render json: { id: t.id, title: t.title }
    end
  end
end
