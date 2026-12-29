// The Rusp extension: starts `rusp lsp` for the workspace and connects
// VS Code's editor features to it over stdio.
const vscode = require("vscode");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { LanguageClient, TransportKind } = require("vscode-languageclient/node");

let client;

// The folder of the Rusp app: the workspace folder with config/routes.rb
// (or a one-file app.rb), else the first such folder below it.
async function appFolder() {
  const folders = vscode.workspace.workspaceFolders || [];
  for (const f of folders) {
    const p = f.uri.fsPath;
    if (fs.existsSync(path.join(p, "config/routes.rb")) || fs.existsSync(path.join(p, "app.rb"))) return p;
  }
  const found = await vscode.workspace.findFiles("**/config/routes.rb", "**/{node_modules,build,tmp,vendor}/**", 1);
  if (found.length > 0) return path.dirname(path.dirname(found[0].fsPath));
  return folders.length > 0 ? folders[0].uri.fsPath : undefined;
}

// The command to run. `rusp.path` when set; else the app's own bin/rusp
// (every Rusp app has one, and it finds the rusp that made the app); else
// `rusp` on PATH. VS Code started from the Dock or Finder does not see the
// PATH a shell profile sets, so the usual install folders are added.
function command(cfg, folder) {
  const set = cfg.get("path", "rusp");
  if (set && set !== "rusp") return set;
  if (folder) {
    const bin = path.join(folder, "bin", "rusp");
    if (fs.existsSync(bin)) return bin;
  }
  return "rusp";
}

function searchPath(env) {
  const home = os.homedir();
  const extra = [path.join(home, ".local/bin"), path.join(home, ".gem/bin"), "/opt/homebrew/bin", "/usr/local/bin"];
  try {
    const gemRoot = path.join(home, ".gem/ruby");
    for (const v of fs.readdirSync(gemRoot)) extra.push(path.join(gemRoot, v, "bin"));
  } catch (_) {
    // no user gem folder
  }
  const parts = (env.PATH || "").split(path.delimiter).filter((p) => p);
  for (const p of extra) if (!parts.includes(p)) parts.push(p);
  return parts.join(path.delimiter);
}

async function activate(context) {
  const cfg = vscode.workspace.getConfiguration("rusp");
  const env = Object.assign({}, process.env);
  env.PATH = searchPath(env);
  if (!cfg.get("spinelAnalysis", true)) env.RUSP_LSP_SPINEL = "0";
  env.RUSP_LSP_DEBOUNCE_MS = String(cfg.get("debounceMs", 400));
  const folder = await appFolder();
  const cmd = command(cfg, folder);
  const run = {
    command: cmd,
    args: ["lsp"],
    transport: TransportKind.stdio,
    options: { env, cwd: folder }
  };
  const output = vscode.window.createOutputChannel("Rusp");
  const clientOptions = {
    documentSelector: [
      { scheme: "file", language: "ruby" },
      { scheme: "file", language: "erb" },
      { scheme: "file", pattern: "**/*.erb" },
      { scheme: "file", pattern: "**/config/locales/*.yml" }
    ],
    outputChannel: output,
    // created, renamed and deleted files re-index the app (views, models, routes, migrations, locales)
    synchronize: {
      fileEvents: vscode.workspace.createFileSystemWatcher("**/{app,config,db,lib}/**/*")
    }
  };
  // the code lens above each test: `rusp test FILE:LINE` in a terminal
  context.subscriptions.push(vscode.commands.registerCommand("rusp.runTest", (where) => {
    const term = vscode.window.terminals.find((t) => t.name === "Rusp test") || vscode.window.createTerminal({ name: "Rusp test", cwd: folder });
    term.show(true);
    term.sendText(`${cmd} test ${where}`);
  }));
  client = new LanguageClient("rusp", "Rusp", { run, debug: run }, clientOptions);
  output.appendLine(`starting ${cmd} lsp in ${folder || "(no folder)"}`);
  // A start that takes more than a moment (the first one downloads the
  // server, once per Rusp version) shows a progress notification until the
  // server answers; what rusp lsp says meanwhile is in the Output panel.
  const starting = client.start();
  const slow = setTimeout(() => {
    vscode.window.withProgress(
      { location: vscode.ProgressLocation.Notification, title: "Rusp: starting the language server", cancellable: false },
      (progress) => {
        progress.report({ message: "the first start installs it, once per Rusp version (Output panel, Rusp)" });
        return starting.catch(() => undefined);
      }
    );
  }, 800);
  try {
    await starting;
  } catch (e) {
    const why = e && e.message ? e.message : String(e);
    const msg = `Rusp: the language server did not start: \`${cmd} lsp\` failed (${why}). ` +
      "The Output panel (Rusp) shows what it said. Set rusp.path to the rusp command, or open the app's folder (its bin/rusp is used).";
    vscode.window.showErrorMessage(msg, "Show Output", "Open Settings").then((pick) => {
      if (pick === "Show Output") output.show(true);
      if (pick === "Open Settings") vscode.commands.executeCommand("workbench.action.openSettings", "rusp.path");
    });
  } finally {
    clearTimeout(slow);
  }
  context.subscriptions.push({ dispose: () => client && client.stop() });
}

function deactivate() {
  return client ? client.stop() : undefined;
}

module.exports = { activate, deactivate };
