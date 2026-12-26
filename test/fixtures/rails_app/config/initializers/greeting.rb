require "notebook/version"

# Don't log the note bodies.
Rails.application.config.filter_parameters += [ :body ]

# Shown on the notes page.
NOTEBOOK_GREETING = "Notes, converted (v#{Notebook::VERSION})"
