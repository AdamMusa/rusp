# Pin npm packages by running ./bin/importmap

pin "application"
pin "highlight.js", to: "highlight.js/core.js"
pin_all_from "vendor/javascript/highlight.js/languages", under: "languages"
