'use strict';
// The `vscode` module as one extension sees it. Anything not implemented here resolves to a stub that records the call
// (host.unsupported), so extensions keep running and the Extensions panel can list what was missing.

const fs = require('fs');
const types = require('./types');
const { Disposable, EventEmitter, Uri, Range, CancellationTokenSource } = types;
const { matchesPath } = require('./glob');

const VERSION = '1.96.0';

function stub(name, record) {
  const target = function () {};
  return new Proxy(target, {
    // Event subscriptions must hand back something disposable, or clients that keep it in a list fail when they stop.
    apply() { record(name); return /\.on[A-Z]\w*$/.test(name) || /\.register\w+$/.test(name) ? new Disposable(() => {}) : undefined; },
    construct() { record(name + ' (constructor)'); return {}; },
    get(_t, prop) {
      if (prop === 'then' || typeof prop === 'symbol') return undefined;
      return stub(name + '.' + prop, record);
    },
  });
}

// Wraps a namespace so reading a missing member yields a recording stub instead of undefined.
function guard(name, object, record) {
  return new Proxy(object, {
    get(t, prop, receiver) {
      if (prop in t || typeof prop === 'symbol' || prop === 'then' || prop === 'toJSON') return Reflect.get(t, prop, receiver);
      return stub(name + '.' + prop, record);
    },
  });
}

function emptyEvent() { return () => new Disposable(() => {}); }

function selectorFilters(selector) {
  const list = Array.isArray(selector) ? selector : [selector];
  return list.map(s => typeof s === 'string' ? { language: s } : s).filter(Boolean);
}

function matchSelector(host, selector, document) {
  return selectorFilters(selector).some(f => {
    if (f.language && f.language !== '*' && f.language !== document.languageId) return false;
    if (f.scheme && f.scheme !== document.uri.scheme) return false;
    if (f.pattern) {
      const pattern = typeof f.pattern === 'string' ? f.pattern : f.pattern.pattern;
      if (!matchesPath(pattern, document.uri.fsPath, host.root)) return false;
    }
    return true;
  });
}

class Memento {
  constructor(file) {
    this.file = file; this.data = {};
    try { this.data = JSON.parse(fs.readFileSync(file, 'utf8')); } catch (e) { /* new state */ }
  }
  keys() { return Object.keys(this.data); }
  get(key, fallback) { return key in this.data ? this.data[key] : fallback; }
  update(key, value) {
    if (value === undefined) delete this.data[key]; else this.data[key] = value;
    try { fs.mkdirSync(require('path').dirname(this.file), { recursive: true }); fs.writeFileSync(this.file, JSON.stringify(this.data)); } catch (e) { /* storage is best effort */ }
    return Promise.resolve();
  }
  setKeysForSync() {}
}

function createContext(host, ext) {
  const path = require('path');
  const id = ext.id.replace(/[^a-zA-Z0-9._-]/g, '_');
  const global = path.join(host.storageRoot, 'global', id);
  const workspace = path.join(host.storageRoot, 'workspace', host.rootHash, id);
  const context = {
    subscriptions: [],
    extensionPath: ext.path, extensionUri: Uri.file(ext.path), extension: ext.api,
    extensionMode: 1,
    globalState: new Memento(path.join(global, 'state.json')), workspaceState: new Memento(path.join(workspace, 'state.json')),
    globalStoragePath: global, globalStorageUri: Uri.file(global),
    storagePath: workspace, storageUri: Uri.file(workspace),
    logPath: path.join(global, 'log'), logUri: Uri.file(path.join(global, 'log')),
    asAbsolutePath: rel => path.join(ext.path, rel),
    // Held in memory only: GitWolf never writes extension secrets to disk.
    secrets: (() => {
      const store = new Map(), changes = new EventEmitter();
      return { get: async k => store.get(k), store: async (k, v) => { store.set(k, v); changes.fire({ key: k }); }, delete: async k => { store.delete(k); changes.fire({ key: k }); }, onDidChange: changes.event };
    })(),
    environmentVariableCollection: { persistent: false, description: undefined, replace() {}, append() {}, prepend() {}, get() {}, forEach() {}, delete() {}, clear() {} },
  };
  global && fs.mkdirSync(global, { recursive: true });
  return context;
}

function createApi(host, ext) {
  const record = name => host.unsupported(ext, name);

  // ---- commands
  const commands = {
    registerCommand(id, callback, thisArg) { return host.registerCommand(ext, id, thisArg ? callback.bind(thisArg) : callback); },
    registerTextEditorCommand(id, callback) { record('commands.registerTextEditorCommand'); return host.registerCommand(ext, id, (...a) => callback(undefined, undefined, ...a)); },
    executeCommand(id, ...args) { return host.executeCommand(ext, id, args); },
    getCommands() { return Promise.resolve([...host.commands.keys()]); },
  };

  // ---- window
  const message = level => async (text, ...rest) => {
    if (rest.length && rest[0] && typeof rest[0] === 'object' && !('title' in rest[0]) && ('modal' in rest[0] || 'detail' in rest[0])) rest.shift();
    const items = rest.map(i => typeof i === 'string' ? i : i && i.title);
    const picked = await host.rpc.request('window/message', { extensionId: ext.id, level, message: String(text), items });
    if (picked === null || picked === undefined) return undefined;
    return rest.find(i => (typeof i === 'string' ? i : i && i.title) === picked);
  };
  let statusIds = 0;
  const window = {
    showInformationMessage: message('info'), showWarningMessage: message('warning'), showErrorMessage: message('error'),
    createOutputChannel(name, options) {
      const channel = name;
      const send = text => host.rpc.notify('output/append', { extensionId: ext.id, channel, text });
      const base = {
        name, append: send, appendLine: t => send(t + '\n'), replace: t => send('\u0000clear\u0000' + t), clear: () => send('\u0000clear\u0000'),
        show() {}, hide() {}, dispose() {},
      };
      if (options && typeof options === 'object' && options.log) {
        const log = level => (m, ...a) => send(`[${level}] ${[m, ...a].map(String).join(' ')}\n`);
        const changes = new EventEmitter();
        return Object.assign(base, { logLevel: 3, onDidChangeLogLevel: changes.event, trace: log('trace'), debug: log('debug'), info: log('info'), warn: log('warn'), error: log('error') });
      }
      return base;
    },
    createStatusBarItem(a, b, c) {
      const named = typeof a === 'string';
      const id = `${ext.id}#${++statusIds}`;
      const item = { id: named ? a : id, alignment: (named ? b : a) || 1, priority: named ? c : b, text: '', tooltip: undefined, command: undefined, name: undefined,
        color: undefined, backgroundColor: undefined, accessibilityInformation: undefined };
      let visible = false, disposed = false;
      const push = () => { if (!disposed) host.rpc.notify('statusBar/update', { id, extensionId: ext.id, text: item.text, tooltip: typeof item.tooltip === 'string' ? item.tooltip : item.tooltip && item.tooltip.value,
        command: typeof item.command === 'string' ? item.command : item.command && item.command.command, alignment: item.alignment, priority: item.priority || 0, visible }); };
      const handler = { set(t, p, v) { t[p] = v; if (['text', 'tooltip', 'command', 'alignment', 'priority'].includes(p)) push(); return true; } };
      const proxy = new Proxy(item, handler);
      item.show = () => { visible = true; push(); };
      item.hide = () => { visible = false; push(); };
      item.dispose = () => { visible = false; push(); disposed = true; host.rpc.notify('statusBar/remove', { id }); };
      return proxy;
    },
    setStatusBarMessage(text, hide) {
      const item = window.createStatusBarItem(1, 0); item.text = String(text); item.show();
      let timer;
      if (typeof hide === 'number') timer = setTimeout(() => item.dispose(), hide);
      return new Disposable(() => { if (timer) clearTimeout(timer); item.dispose(); });
    },
    withProgress(_options, task) { return Promise.resolve(task({ report() {} }, new CancellationTokenSource().token)); },
    showQuickPick() { record('window.showQuickPick'); return Promise.resolve(undefined); },
    showInputBox() { record('window.showInputBox'); return Promise.resolve(undefined); },
    showOpenDialog() { record('window.showOpenDialog'); return Promise.resolve(undefined); },
    showSaveDialog() { record('window.showSaveDialog'); return Promise.resolve(undefined); },
    showTextDocument() { record('window.showTextDocument'); return Promise.resolve(undefined); },
    createTerminal() { record('window.createTerminal'); return stub('terminal', record); },
    tabGroups: { all: [], activeTabGroup: { tabs: [], isActive: true, viewColumn: 1 }, onDidChangeTabs: emptyEvent(), onDidChangeTabGroups: emptyEvent() },
    activeTextEditor: undefined, visibleTextEditors: [], terminals: [], state: { focused: true },
    onDidChangeActiveTextEditor: emptyEvent(), onDidChangeVisibleTextEditors: emptyEvent(), onDidChangeTextEditorSelection: emptyEvent(),
    onDidChangeWindowState: emptyEvent(), onDidOpenTerminal: emptyEvent(), onDidCloseTerminal: emptyEvent(), onDidChangeActiveTerminal: emptyEvent(),
  };

  // ---- workspace
  const folderName = require('path').basename(host.root || '');
  const folders = host.root ? [{ uri: Uri.file(host.root), name: folderName, index: 0 }] : undefined;
  const workspace = {
    rootPath: host.root || undefined, name: host.root ? folderName : undefined,
    workspaceFolders: folders, workspaceFile: undefined, isTrusted: true, notebookDocuments: [],
    get textDocuments() { return [...host.documents.values()]; },
    getWorkspaceFolder: uri => folders && uri && (uri.fsPath === host.root || uri.fsPath.startsWith(host.root + '/')) ? folders[0] : undefined,
    asRelativePath(pathOrUri, includeFolder) {
      const p = typeof pathOrUri === 'string' ? pathOrUri : pathOrUri.fsPath;
      return host.root && p.startsWith(host.root + '/') ? (includeFolder ? folderName + '/' : '') + p.slice(host.root.length + 1) : p;
    },
    getConfiguration(section) { return host.configuration(section); },
    onDidChangeConfiguration: host.events.config.event,
    onDidOpenTextDocument: host.events.open.event, onDidCloseTextDocument: host.events.close.event,
    onDidChangeTextDocument: host.events.change.event, onDidSaveTextDocument: host.events.save.event,
    onWillSaveTextDocument: host.events.willSave.event,
    onDidChangeWorkspaceFolders: emptyEvent(), onDidCreateFiles: emptyEvent(), onDidDeleteFiles: emptyEvent(), onDidRenameFiles: emptyEvent(),
    onWillCreateFiles: emptyEvent(), onWillDeleteFiles: emptyEvent(), onWillRenameFiles: emptyEvent(), onDidGrantWorkspaceTrust: emptyEvent(),
    onDidSaveNotebookDocument: emptyEvent(), onDidOpenNotebookDocument: emptyEvent(), onDidCloseNotebookDocument: emptyEvent(), onDidChangeNotebookDocument: emptyEvent(),
    createFileSystemWatcher() {
      record('workspace.createFileSystemWatcher (file events are not delivered)');
      const e = emptyEvent();
      return { onDidCreate: e, onDidChange: e, onDidDelete: e, ignoreCreateEvents: false, ignoreChangeEvents: false, ignoreDeleteEvents: false, dispose() {} };
    },
    async openTextDocument(arg) {
      if (typeof arg === 'string') arg = Uri.file(arg);
      if (arg instanceof Uri || (arg && arg.fsPath !== undefined)) {
        const uri = Uri.parse(arg.toString ? arg.toString() : String(arg));
        const open = host.documents.get(uri.toString());
        if (open) return open;
        const text = await fs.promises.readFile(uri.fsPath, 'utf8');
        return host.createDocument(uri, host.languageForPath(uri.fsPath), 0, text);
      }
      record('workspace.openTextDocument (untitled)');
      return host.createDocument(Uri.parse('untitled:Untitled-1'), (arg && arg.language) || 'plaintext', 0, (arg && arg.content) || '');
    },
    fs: {
      readFile: async uri => new Uint8Array(await fs.promises.readFile(uri.fsPath)),
      stat: async uri => { const s = await fs.promises.stat(uri.fsPath); return { type: s.isDirectory() ? 2 : 1, ctime: s.ctimeMs, mtime: s.mtimeMs, size: s.size }; },
      readDirectory: async uri => (await fs.promises.readdir(uri.fsPath, { withFileTypes: true })).map(d => [d.name, d.isDirectory() ? 2 : d.isSymbolicLink() ? 64 : 1]),
      writeFile() { record('workspace.fs.writeFile'); return Promise.reject(new types.FileSystemError('GitWolf extensions cannot write files yet')); },
      delete() { record('workspace.fs.delete'); return Promise.reject(new types.FileSystemError('GitWolf extensions cannot delete files yet')); },
      createDirectory() { record('workspace.fs.createDirectory'); return Promise.reject(new types.FileSystemError('GitWolf extensions cannot create folders yet')); },
    },
  };

  // ---- languages
  const register = (kind, selector, provider, extra) => host.registerProvider(ext, kind, selector, provider, extra || {});
  const languages = {
    match(selector, document) { return matchSelector(host, selector, document) ? 10 : 0; },
    getLanguages: () => Promise.resolve(host.languageIds()),
    registerCompletionItemProvider(selector, provider, ...triggers) { return register('completion', selector, provider, { triggerCharacters: triggers }); },
    registerHoverProvider: (s, p) => register('hover', s, p),
    registerDefinitionProvider: (s, p) => register('definition', s, p),
    registerDeclarationProvider: (s, p) => register('declaration', s, p),
    registerTypeDefinitionProvider: (s, p) => register('typeDefinition', s, p),
    registerImplementationProvider: (s, p) => register('implementation', s, p),
    registerReferenceProvider: (s, p) => register('references', s, p),
    registerDocumentSymbolProvider: (s, p) => register('documentSymbol', s, p),
    registerDocumentFormattingEditProvider: (s, p) => register('documentFormatting', s, p),
    registerDocumentRangeFormattingEditProvider: (s, p) => register('documentRangeFormatting', s, p),
    registerCodeActionsProvider: (s, p, meta) => register('codeAction', s, p, { kinds: meta && meta.providedCodeActionKinds ? meta.providedCodeActionKinds.map(k => k.value) : undefined }),
    createDiagnosticCollection(name) { return host.createDiagnosticCollection(ext, name || 'default'); },
    getDiagnostics(uri) { return host.getDiagnostics(uri); },
    onDidChangeDiagnostics: host.events.diagnostics.event,
    setLanguageConfiguration() { record('languages.setLanguageConfiguration'); return new Disposable(() => {}); },
    setTextDocumentLanguage(doc) { record('languages.setTextDocumentLanguage'); return Promise.resolve(doc); },
  };
  for (const name of ['registerSignatureHelpProvider', 'registerRenameProvider', 'registerDocumentHighlightProvider', 'registerFoldingRangeProvider',
    'registerDocumentLinkProvider', 'registerInlayHintsProvider', 'registerDocumentSemanticTokensProvider', 'registerDocumentRangeSemanticTokensProvider',
    'registerSelectionRangeProvider', 'registerWorkspaceSymbolProvider', 'registerCodeLensProvider', 'registerColorProvider', 'registerOnTypeFormattingEditProvider',
    'registerCallHierarchyProvider', 'registerTypeHierarchyProvider', 'registerLinkedEditingRangeProvider', 'registerInlineCompletionItemProvider',
    'registerEvaluatableExpressionProvider', 'registerInlineValuesProvider', 'registerDocumentDropEditProvider']) {
    languages[name] = () => { record('languages.' + name); return new Disposable(() => {}); };
  }

  // ---- env
  const env = {
    appName: 'GitWolf', appRoot: host.appRoot || '', appHost: 'desktop', uriScheme: 'gitwolf', language: 'en', remoteName: undefined,
    machineId: host.machineId, sessionId: host.sessionId, shell: '/bin/zsh', isNewAppInstall: false, isTelemetryEnabled: false, uiKind: 1,
    onDidChangeTelemetryEnabled: emptyEvent(), onDidChangeShell: emptyEvent(),
    clipboard: { readText: () => { record('env.clipboard.readText'); return Promise.resolve(''); }, writeText: () => { record('env.clipboard.writeText'); return Promise.resolve(); } },
    openExternal: async uri => { try { return !!(await host.rpc.request('window/openExternal', { url: uri.toString() })); } catch (e) { return false; } },
    asExternalUri: async uri => uri,
    createTelemetryLogger() { return { logUsage() {}, logError() {}, dispose() {}, onDidChangeEnableStates: emptyEvent(), isUsageEnabled: false, isErrorsEnabled: false }; },
  };

  // ---- extensions
  const extensions = {
    getExtension: id => { const e = host.extensions.get(String(id).toLowerCase()); return e ? e.api : undefined; },
    get all() { return [...host.extensions.values()].map(e => e.api); },
    onDidChange: emptyEvent(),
  };

  const api = Object.assign({}, types, {
    version: VERSION,
    commands: guard('commands', commands, record), window: guard('window', window, record), workspace: guard('workspace', workspace, record),
    languages: guard('languages', languages, record), env: guard('env', env, record), extensions: guard('extensions', extensions, record),
    l10n: { t: (m, ...a) => String(typeof m === 'string' ? m : m.message).replace(/\{(\d+)\}/g, (_, i) => a[i]), bundle: undefined, uri: undefined },
    debug: stub('debug', record), tasks: stub('tasks', record), scm: stub('scm', record), authentication: stub('authentication', record),
    notebooks: stub('notebooks', record), tests: stub('tests', record), chat: stub('chat', record), lm: stub('lm', record),
    comments: stub('comments', record), Uri,
  });
  return guard('vscode', api, record);
}

module.exports = { createApi, createContext, matchSelector, selectorFilters, VERSION };
