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

The extension runs the app's own `bin/rusp lsp` (every Rusp app has one;
it finds the rusp that made the app), so it works when VS Code is started
from the Dock or Finder, which don't see the PATH a shell profile sets.
If the server can't start, VS Code says so and the Output panel ("Rusp")
shows why.

Settings: `rusp.path` (the rusp command, default `rusp`: the app's
bin/rusp, else `rusp` on PATH),
`rusp.spinelAnalysis`, `rusp.debounceMs`, `rusp.trace.server`. Rusp's
docs/tooling.md ("Editor support") has the rest and the other editors.
