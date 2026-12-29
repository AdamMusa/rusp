# Rusp for VS Code

A small client for `rusp lsp`, the Rusp language server: diagnostics while
you type, completion, go to definition, hover and outlines in Rusp apps,
and ERB highlighting (VS Code's own HTML and Ruby grammars inside the tags).

Not published. Build it locally (Node needed, nothing global):

```sh
cd editors/vscode
npm install                      # vscode-languageclient and vsce into ./node_modules
npm run package                  # -> rusp.vsix
code --install-extension rusp.vsix
```

The extension runs the app's own `bin/rusp lsp` (every Rusp app has one;
it finds the rusp that made the app), so it works when VS Code is started
from the Dock or Finder, which don't see the PATH a shell profile sets.
A start that takes more than a moment (the first one installs the
server, once per Rusp version) shows a progress notification; if the
server can't start, VS Code says so and the Output panel ("Rusp") shows
why. The folder must be trusted: in Restricted Mode VS Code says the
extension is off, since it runs the app's bin/rusp.

Settings: `rusp.path` (the rusp command, default `rusp`: the app's
bin/rusp, else `rusp` on PATH),
`rusp.spinelAnalysis`, `rusp.debounceMs`, `rusp.trace.server`. Rusp's
docs/tooling.md ("Editor support") has the rest and the other editors.
