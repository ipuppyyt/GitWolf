# Extension host (macOS)

GitWolf IDE can run VS Code extensions that contain code, such as language servers, linters and formatters. Declarative
extensions (themes, snippets, grammars, icon themes) never needed this and work without it. The host is **direct-download builds
only**: the Mac App Store sandbox cannot start a helper runtime (`docs/APPSTORE.md`), so there the Extensions panel keeps the
"runs code" warning.

Code: `apple/Resources/exthost/*.js` (Node side), `Sources/GitWolfCore/ExtensionHost/` (JSON-RPC, runtime lookup, trust, process),
`Sources/GitWolfApp/Editor/ExtensionHostController.swift` (one per IDE window), `Resources/monaco/index.html` (`gw.ext`, Monaco side).

## Shape

```
IDE window ── Monaco (WKWebView) ◄── gw.ext / postMessage ──► ExtensionHostController (Swift)
                                                                   │  JSON-RPC 2.0, one JSON object per line, stdin/stdout
                                                              node host.js   ◄── one process per window
                                                                   ├─ vscode module shim (api.js, types.js, documents.js)
                                                                   └─ extension code, and whatever it spawns (language servers)
```

* One host process per IDE window, started only when an enabled, trusted extension in that window needs it. Closing the window,
  or the app dying (stdin closes), ends it.
* The host never touches git, never sees the Monaco webview, and runs outside the app process.
* stdout is the protocol channel. The host redirects `console.*` and `process.stdout.write` to stderr; stderr lines are kept
  in a ring buffer (`hostLog`) and are not sent anywhere.

## Node runtime: bundle versus system

| | Bundled, pinned binary (chosen) | Require a system Node |
|---|---|---|
| Same behaviour on every Mac | yes | no (any version, often none: GUI apps do not inherit shell `PATH`) |
| Install steps for users | none | install Node, point GitWolf at it |
| Supply chain | fixed version, SHA-256 checked at build time | whatever is installed |
| Cost | about 100 MB in the app, must be signed with JIT entitlements | none |

`Scripts/fetch-node.sh` downloads the official tarball for the build machine's architecture (`GITWOLF_NODE_ARCH` overrides),
verifies a SHA-256 pinned in the script and keeps only `bin/node` and the licence in `Resources/node/` (git-ignored).
`Scripts/bundle.sh` copies it to `Contents/Resources/node/` next to `exthost/` and signs it with `Resources/Node.entitlements`
(`allow-jit`, `allow-unsigned-executable-memory`, `disable-library-validation`; only relevant with `HARDENED=1`).
To upgrade, change the version and both digests in the script together. `bundle-appstore.sh` does not ship either.

Lookup order (`NodeRuntime.locate`): `GITWOLF_NODE`, the bundled binary, `/opt/homebrew/bin/node`, `/usr/local/bin/node`, any
`node` on `PATH`, the newest `~/.nvm` install. Node 18 or newer is required. If none is found the Extensions panel says so.

## Trust model

Extensions are **untrusted code**. Node cannot be sandboxed from inside the process, so GitWolf limits what it can and is
honest about the rest.

What GitWolf does:

1. **Separate process.** The host is a child process of the app, not code in it. A crash or hang cannot take the IDE down, and the
   app can kill it at any time (Restart, Stop and Revoke Trust, window close).
2. **Ask before the first run of each extension.** A dialog names the extension and publisher and states what running it
   means. Approval is stored per `id@version` in `Extensions/trust.json`, so an update asks again. Declining keeps the
   extension installed and its themes, grammars and snippets working; it just never starts. Prompts appear when the extension
   would activate (matching file opened, or `*`, `onStartupFinished`, `workspaceContains` at window open), not at install time.
   Untrusted extensions are never loaded into the host process at all.
3. **No secrets in its environment.** The host starts from an empty environment and receives only `HOME`, `USER`, `LOGNAME`,
   `LANG`, `LC_*`, `TMPDIR`, `SHELL` and a fixed `PATH`. Not passed: `GIT_ASKPASS` and other GitWolf variables, provider tokens,
   `SSH_AUTH_SOCK`, cloud credentials, proxy URLs. Language servers the extension starts inherit this environment.
   GitWolf credentials live in the keychain and are never given to the host or put on its command line.
4. **Nothing on the command line or in URLs.** The host is started with its script path only; the workspace root, storage
   folder and extension paths go over the RPC pipe. `window.openExternal` accepts only `http`, `https` and `mailto`.
5. **`SecretStorage` is memory-only.** `context.secrets` never writes to disk.
6. **Telemetry off.** `env.isTelemetryEnabled` is false and `telemetry.telemetryLevel` defaults to `off`.
7. **Read-only workspace API.** `workspace.fs.writeFile`, `delete` and `createDirectory` refuse and are listed as unsupported.
   Edits reach the editor only through providers the user invokes (formatting, code actions).
8. **Bounded answers.** Provider calls time out after 20 s; the line buffer is capped; the output panel keeps 200 KB per extension.

What GitWolf cannot do: once the user trusts an extension, its code runs with the user's file and network permissions. It can
read your home folder, make network calls, and start programs (that is how language servers work). Trust only publishers you
would trust with a shell. Possible later hardening: a `sandbox-exec` profile for the host, per-extension network prompts.

## Protocol

JSON-RPC 2.0 over stdio, UTF-8, one JSON value per line (`JSONRPCConnection`, `rpc.js`). Both sides may send requests and
notifications.

App → host: `initialize {root, storageRoot, userSettings, appRoot, extensions[{id,path}]}`, `extension/add`,
`document/open|change|close|save|language` (notifications; `change` carries Monaco's `rangeOffset/rangeLength/text` per edit),
`provider/invoke {handle, method, uri, position, range, context, options, itemId, requestId}`, `provider/cancel`,
`command/execute {id, args}`, `config/reload`, `debug/state`, `shutdown`.

Host → app: `extension/state {id, state, error}` (`inactive`, `activating`, `active`, `failed`), `extension/unsupported {id, api}`,
`languages/register {handle, kind, languages, extensionId, triggerCharacters?, kinds?}` and `languages/unregister`,
`diagnostics/set {owner, uri, markers}` (Monaco marker shape, 1-based), `commands/register|unregister`,
`statusBar/update|remove`, `output/append`, `host/log`; requests `window/message {level, message, items}` (answer: the chosen
item or null) and `window/openExternal`.

Positions and ranges cross the pipe in Monaco's form (1-based `lineNumber`/`column`); the host converts to and from VS Code's
0-based form. Document URIs are absolute `file://` URIs; the app rewrites URIs in answers to Monaco's model URIs
(`file:///<path in repository>`). Documents outside the repository root are not bridged.

## The `vscode` module

Each extension gets its own `vscode` object (`require('vscode')` is intercepted per extension folder).

Implemented: `commands` (register, execute, extension-activating `onCommand`), `window` (information, warning and error
messages, output channels including log channels, status bar items, `setStatusBarMessage`, `withProgress`), `workspace`
(`rootPath`, `workspaceFolders`, `textDocuments`, `getConfiguration`, open, close, change and save events, configuration
change event, `openTextDocument`, read-only `fs`), `languages` (`match`, completion with resolve, hover, definition,
declaration, type definition, implementation, references, document symbols, document and range formatting, code actions,
diagnostic collections, `getDiagnostics`), `env`, `extensions`, `l10n`, `Uri`, `Position`, `Range`, `Selection`, `Location`,
`Disposable`, `EventEmitter`, `CancellationTokenSource`, `Diagnostic`, `CompletionItem`, `MarkdownString`, `SnippetString`,
`TextEdit`, `WorkspaceEdit`, `CodeAction` and the common enums. Extension context: subscriptions, global and workspace state,
storage folders, `asAbsolutePath`.

Configuration values come from, in increasing priority: defaults declared in installed extensions' `contributes.configuration`,
`<Application Support>/GitWolf/ExtensionHost/settings.json`, the workspace's `.vscode/settings.json`, and `update()` calls
(held in memory).

Activation: `*`, `onStartupFinished`, `onLanguage:<id>`, `workspaceContains:<glob>` (scanned to depth 5, 20,000 entries),
`onCommand:<id>`, plus the `onLanguage` and `onCommand` events VS Code derives from `contributes.languages` and
`contributes.commands`.

### Unsupported API

Anything missing resolves to a recording stub: calling or constructing it does nothing and is reported as
`extension/unsupported`. The Extensions panel shows the count in the extension's row and lists every call on its page.
Known gaps in phase 1: file system watchers (created but never fire), `window.showQuickPick`/`showInputBox`/dialogs/terminals/
`showTextDocument`, tree views, webviews, `workspace.applyEdit`, `findFiles`, text document content providers, built-in commands
(`editor.action.*`), signature help, rename, document highlights, folding, links, inlay hints, semantic tokens, code lens, debug,
tasks, authentication, notebooks, chat and language model APIs, active text editor and selections, `onWillSave` waiting.

## Language servers (`vscode-languageclient`)

`vscode-languageclient` is bundled inside the extensions that use it. The shim is built for it (it is not modified): it spawns the server
(stdio, pipe or `fork` with IPC, from the extension folder), mirrors documents through `workspace.textDocuments` and the
text document events, registers providers on `languages.*`, and writes diagnostics to a `DiagnosticCollection`. The host
turns those into Monaco markers, completion, hover, go to definition (also across files: the editor opener asks the window to
open the file), formatting and code actions through the `window.gw` bridge.

**Verification status.** Besides the fixture language server (below), Red Hat YAML 2.1 from Open VSX was run through
`Scripts/exthost-smoke.js`: it activates on a YAML document, its real `vscode-languageclient` starts the bundled server over
IPC, and diagnostics and document symbols arrive in Monaco form. Unsupported calls it made: `createFileSystemWatcher`,
`registerTextDocumentContentProvider`, and the code lens, on-type formatting, rename, document link, folding range and
selection range providers. The IDE UI itself (rendering, trust prompt) was not exercised by eye.

Tests (`swift test`): `JSONRPCTests` (framing, errors, ordering, timeouts), `ExtensionRuntimeTests` (environment, trust,
activation parsing, runtime lookup) and `ExtensionHostIntegrationTests`, which run the real `host.js` under Node against
`Tests/GitWolfCoreTests/Fixtures`: an extension exercising the API surface and one that spawns a small stdio language server.
They skip when no Node 18+ is found (set `GITWOLF_NODE=/path/to/node`).

To try a real extension without the UI: `node apple/Scripts/exthost-smoke.js <unpacked extension folder> <file> <language id>`.

## Not done in phase 1

Signature help, rename, folding, semantic tokens; file watching; writing files and `applyEdit`; quick pick and input box;
per-extension settings UI; extension host for the Windows and Linux ports (they need their own implementation, see `PORTING.md`).
