# Rusp for VS Code

A small client for `rusp lsp`, the Rusp language server: diagnostics while
you type, completion, go to definition, hover and outlines in Rusp apps,
and ERB highlighting (VS Code's own HTML and Ruby grammars inside the tags).

Not published. Build it locally (Node needed, nothing global):

```sh
cd editors/vscode
npm install                      # vscode-languageclient into ./node_modules
npx @vscode/vsce package         # -> rusp-0.1.0.vsix
code --install-extension rusp-0.1.0.vsix
```

Settings: `rusp.path` (the rusp command, default `rusp`),
`rusp.spinelAnalysis`, `rusp.debounceMs`, `rusp.trace.server`. Rusp's
docs/tooling.md ("Editor support") has the rest and the other editors.
