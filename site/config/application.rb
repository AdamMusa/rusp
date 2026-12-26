# The site of Rusp's documentation. The code after the class runs once
# Rusp has loaded.
module Site
  class Application < Rusp::Application
  end
end

# The guides are the repository's docs/*.md and README.md, embedded in the
# binary at build time and rendered by Rusp::Markdown (app/helpers/guides.rb).
Rusp.embed_files "docs", "../docs/*.md", "../README.md"
