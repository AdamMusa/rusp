# The site of Rusp's documentation: a landing page and the guides, which
# are the repository's README.md and docs/*.md, embedded in the binary at
# build time and rendered by Rusp::Markdown (see app/helpers/guides.rb).
Rusp.embed_files "docs", "../docs/*.md", "../README.md"
