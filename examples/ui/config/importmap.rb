# JavaScript as ES modules through an import map (Rails 8's default).
pin "application"
pin "@hotwired/turbo", to: "turbo.min.js"            # Facet's vendored Turbo 8
pin "confetti", to: "confetti.js", preload: false     # vendor/javascript
pin_all_from "app/javascript/controllers", under: "controllers"
