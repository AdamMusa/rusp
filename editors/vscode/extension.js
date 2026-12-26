// The Rusp extension: starts `rusp lsp` for the workspace and connects
// VS Code's editor features to it over stdio.
const vscode = require("vscode");
const { LanguageClient, TransportKind } = require("vscode-languageclient/node");

let client;

function activate(context) {
  const cfg = vscode.workspace.getConfiguration("rusp");
  const env = Object.assign({}, process.env);
  if (!cfg.get("spinelAnalysis", true)) env.RUSP_LSP_SPINEL = "0";
  env.RUSP_LSP_DEBOUNCE_MS = String(cfg.get("debounceMs", 400));
  const folder = vscode.workspace.workspaceFolders && vscode.workspace.workspaceFolders[0];
  const run = {
    command: cfg.get("path", "rusp"),
    args: ["lsp"],
    transport: TransportKind.stdio,
    options: { env, cwd: folder ? folder.uri.fsPath : undefined }
  };
  const clientOptions = {
    documentSelector: [
      { scheme: "file", language: "ruby" },
      { scheme: "file", language: "erb" },
      { scheme: "file", pattern: "**/config/locales/*.yml" }
    ],
    // created, renamed and deleted files re-index the app (views, models, routes, migrations, locales)
    synchronize: {
      fileEvents: vscode.workspace.createFileSystemWatcher("**/{app,config,db,lib}/**/*")
    }
  };
  client = new LanguageClient("rusp", "Rusp", { run, debug: run }, clientOptions);
  client.start();
  context.subscriptions.push({ dispose: () => client && client.stop() });
}

function deactivate() {
  return client ? client.stop() : undefined;
}

module.exports = { activate, deactivate };
