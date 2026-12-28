class PagesController < ApplicationController
  def home
    render inertia: "Home", props: { count: Note.count }
  end
end
