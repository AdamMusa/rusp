# The allocation probe of script/budgets: the benchmark app's pages
# (examples/hello) and /gc, the bytes the worker's collector has counted
# since its last collection (GC.stat). With the collector's threshold
# raised past the run, the difference across N requests is what they
# allocated.
require_relative "../../../lib/rusp"

class ApplicationController < Rusp::Controller
end

class PagesController < ApplicationController
  def hello
    render plain: "Hello, World!"
  end

  def json
    render json: { message: "Hello, World!" }
  end

  def gc
    render plain: GC.stat(:bytes).to_s # (Spinel's GC.stat hash has string keys; GC.stat(:bytes) reads it in both)
  end
end

Rusp.routes do
  root "pages#hello"
  get "/json", to: "pages#json"
  get "/gc", to: "pages#gc"
end

Rusp.run
