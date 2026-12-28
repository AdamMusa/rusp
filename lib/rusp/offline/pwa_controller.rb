# The progressive web app's two files, from app/views/pwa:
#
#   # config/routes.rb (rusp generate pwa adds them)
#   get "/manifest.json", to: "rusp/pwa#manifest", as: :pwa_manifest
#   get "/service-worker", to: "rusp/pwa#service_worker", as: :pwa_service_worker
#
# manifest.json.erb is compiled like any template (its `<%= %>` are not
# HTML-escaped); service-worker.js is served after Rusp's offline runtime
# and the app's offline config (Rusp::Offline.service_worker_js). The
# build also registers it under the second controller name that
# docs/offline.md lists, so converted apps keep their route lines.
class Rusp::PwaController < Rusp::Controller
  def manifest
    out = +""
    rusp_pwa_manifest(out)
    response.headers["Cache-Control"] = "no-cache"
    render plain: out, content_type: "application/manifest+json; charset=utf-8"
  end

  def service_worker
    # Always revalidated, so a deploy reaches open pages at their next check.
    response.headers["Cache-Control"] = "no-cache"
    response.headers["Service-Worker-Allowed"] = "/"
    render plain: Rusp::Offline.service_worker_js, content_type: "text/javascript; charset=utf-8"
  end
end
