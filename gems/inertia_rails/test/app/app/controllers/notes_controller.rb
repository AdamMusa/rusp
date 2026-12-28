class NotesController < ApplicationController
  def create
    note = Note.new(title: params[:title].to_s)
    if note.save
      redirect_to "/"
    else
      redirect_to "/", inertia: { errors: note.errors }
    end
  end

  def base
    redirect_to("/", inertia: { errors: { base: "Something went wrong" } })
  end

  def first
    note = Note.new(title: "")
    note.valid?
    inertia_errors(note.errors)
    redirect_to "/"
  end

  def update
    redirect_to "/"
  end

  def sign_out
    session[:user] = "ada"
    redirect_to "/", status: :see_other, inertia: { clear_history: true }
  end
end
