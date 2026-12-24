class PagesController < ApplicationController
  def home
  end

  def ping
    render plain: "pong"
  end
end
