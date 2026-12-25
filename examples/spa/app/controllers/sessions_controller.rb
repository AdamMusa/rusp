class SessionsController < ApplicationController
  def new
    render inertia: "Login"
  end

  def create
    name = params[:name].to_s.strip
    if name.empty? || params[:password].to_s != "secret"
      inertia_errors(name.empty? ? { name: "can't be blank" } : { password: "is wrong (try secret)" })
      redirect_to "/login"
    else
      session[:user] = name
      redirect_to "/dashboard", notice: "Welcome, #{name}"
    end
  end

  def destroy
    session.delete(:user)
    redirect_to "/"
  end
end
