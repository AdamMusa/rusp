class PagesController < ApplicationController
  def home
    render inertia: "Home", props: { message: "Hello from Facet", now: Time.now.utc.strftime("%H:%M:%S") }
  end

  # Not an Inertia page: a client visit gets 409 + X-Inertia-Location and
  # leaves the app; a browser gets a plain redirect.
  def docs
    inertia_location "https://inertiajs.com"
  end
end
