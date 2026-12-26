# The Rusp site

Rusp's website and guides, as a Rusp app: a landing page, and the
repository's `docs/*.md` rendered by `Rusp::Markdown`, with search and
light and dark themes.

```sh
bin/dev                          # http://localhost:3000, rebuilt on every change
bin/rusp test                    # the tests in test/
bin/rusp build                   # bin/site
bin/rusp export ../_site         # the static site (add --base /rusp for GitHub Pages)
```

`test/site_feature_test.rb` (in the repository) builds the site, checks every
page and link, and checks the export.
