# The app test/security_feature_test.rb attacks: one endpoint per class of
# attack the framework must stop (it is not an example of good code: most
# actions pass request data straight to the API under test).
#   bin/rusp build test/security/app.rb -o build/security
require_relative "../../lib/rusp"

class ApplicationController < Rusp::Controller
end

class SecController < ApplicationController
  skip_forgery_protection

  def ping
    render plain: "pong"
  end

  # The session: forged or foreign cookies must not be accepted.
  def whoami
    render plain: "user=#{session[:user_id]}"
  end

  def login
    session[:user_id] = params[:id].to_s
    render plain: "ok"
  end

  # Header injection: request data reaching response header lines.
  def redirect
    redirect_to params[:to].to_s
  end

  def echo_header
    response.headers["X-Echo"] = params[:v].to_s
    response.headers[params[:name].to_s] = "1" if params[:name]
    render plain: "ok"
  end

  def echo_param
    render plain: "a=#{params[:a]}"
  end

  def echo_size
    render plain: "size=#{request.body.bytesize} sum=#{request.body.sum}"
  end

  def links
    render html: link_to("site", params[:url].to_s) + button_to("Delete", "/forms", confirm: params[:c].to_s)
  end

  def sign
    cookies.signed[params[:name].to_s] = params[:v].to_s
    render plain: "ok"
  end

  def signed
    render plain: "v=#{cookies.signed[params[:name].to_s]}"
  end

  def nonce
    render plain: "nonce=#{content_security_policy_nonce}"
  end

  def boom
    raise "boom"
  end

  # A path param: nil only if absent, never from the URL's bytes.
  def token
    t = params[:t]
    render plain: t.nil? ? "t=nil" : "t=#{t.bytesize}"
  end

  def echo_type
    render plain: "ok", content_type: params[:t].to_s
  end
end

# A cookie-authenticated WebSocket: exactly what a hostile page would
# like to open in a victim's browser.
class ApplicationConnection < Rusp::CableConnection
  def connect
    self[:user_id] = session[:user_id].to_s
  end
end

class EchoChannel < Rusp::Channel
  def subscribed
    stream_from "echo"
  end

  def say(data)
    transmit({ "user" => connection[:user_id].to_s, "said" => data["text"].to_s })
  end
end

# Declares nothing about CSRF: protection must be on by default.
class FormsController < ApplicationController
  def create
    render plain: "created"
  end
end

# The CSP DSL (content_security_policy), when the test asks for it.
if ENV["SEC_CSP_DSL"] == "1"
  Rusp.content_security_policy do |p|
    p.default_src :self
    p.img_src :self, :data, "https://cdn.example.com"
    p.object_src :none
    p.script_src :self, :nonce
  end
  Rusp.permissions_policy do |p|
    p.camera :none
    p.geolocation :self
  end
end

Rusp.routes do
  post "/forms", to: "forms#create"
  cable "/cable"
  get "/ping", to: "sec#ping"
  get "/whoami", to: "sec#whoami"
  get "/login", to: "sec#login"
  get "/redirect", to: "sec#redirect"
  get "/echo_header", to: "sec#echo_header"
  get "/echo_type", to: "sec#echo_type"
  get "/links", to: "sec#links"
  get "/sign", to: "sec#sign"
  get "/nonce", to: "sec#nonce"
  get "/boom", to: "sec#boom"
  get "/signed", to: "sec#signed"
  post "/echo_param", to: "sec#echo_param"
  post "/echo_size", to: "sec#echo_size"
  get "/echo_param", to: "sec#echo_param"
  get "/token/:t", to: "sec#token"
end

Rusp.run
