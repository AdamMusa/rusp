class DogsController < ApplicationController
  def index
    dogs = Dog.order(:id).to_a
    render json: { names: dogs.map(&:name), count: Dog.count, oldest: Dog.maximum(:age) }
  end

  def create
    dog = Dog.new(name: params[:name], age: params[:age].to_i)
    if dog.save
      render json: { id: dog.id, posts: Post.count }, status: :created
    else
      render json: { errors: dog.errors.full_messages }, status: :unprocessable_entity
    end
  end

  # A transaction on the animals database: rolled back as a whole; a post
  # written meanwhile goes to the primary, outside it (as in Rails).
  def transfer
    Dog.transaction do
      Dog.create!(name: "Rex", age: 3)
      Post.create!(title: "outside the animals transaction")
      raise ActiveRecord::Rollback if params[:rollback] == "1"
    end
    render json: { dogs: Dog.count, posts: Post.count }
  end
end
