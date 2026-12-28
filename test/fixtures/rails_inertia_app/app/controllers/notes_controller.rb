class NotesController < ApplicationController
  def create
    note = Note.new(title: params[:title])
    if note.save
      redirect_to root_path, inertia: { clear_history: true }
    else
      redirect_to root_path, inertia: { errors: note.errors }
    end
  end
end
