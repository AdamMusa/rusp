# JavaScript as ES modules through an import map.
pin "application"
pin "@hotwired/turbo", to: "turbo.min.js"            # Rusp's vendored Turbo 8
pin "confetti", to: "confetti.js", preload: false     # vendor/javascript
pin_all_from "app/javascript/controllers", under: "controllers"
