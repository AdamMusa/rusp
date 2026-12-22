# Runs before your models and controllers load.
Facet.api_only!
# The dev server of your frontend (Vite, Next, ...). "*" allows any origin.
Facet.cors origins: ["http://localhost:5173", "http://localhost:3000"], credentials: true
