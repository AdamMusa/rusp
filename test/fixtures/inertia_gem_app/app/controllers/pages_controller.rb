class PagesController < ApplicationController
  def home
    render inertia: "Home", props: {
      count: Note.count,
      later: -> { "computed" },
      report: InertiaRails.optional { "expensive" },
      stamp: InertiaRails.always { "always" }
    }
  end

  def version
    render plain: InertiaRails.configuration.version
  end

  def encrypted
    render inertia: "Secret", props: { ok: true }, encrypt_history: true
  end

  def away
    inertia_location "https://example.com/elsewhere"
  end
end
