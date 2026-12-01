#!/usr/bin/env node
'use strict';
// GitWolf extension host: runs VS Code extensions in this process and talks to the app over JSON-RPC on stdio.
// Protocol and trust model: docs/EXTENSION-HOST.md.

const fs = require('fs');
const path = require('path');
const Module = require('module');
const crypto = require('crypto');

// stdout carries the protocol. Keep a private writer and send everything else to stderr.
const writeProtocol = process.stdout.write.bind(process.stdout);
process.stdout.write = (chunk, enc, cb) => process.stderr.write(chunk, enc, cb);
for (const level of ['log', 'info', 'debug', 'warn', 'error']) console[level] = (...a) => process.stderr.write(a.map(String).join(' ') + '\n');

const { Rpc } = require('./rpc');
const types = require('./types');
const { TextDocument } = require('./documents');
const { createApi, createContext, matchSelector, selectorFilters } = require('./api');
const { matches } = require('./glob');
const { Disposable, EventEmitter, Uri, Position, Range, CancellationTokenSource } = types;

const VS_TO_MONACO_KIND = [18, 0, 1, 2, 3, 4, 5, 7, 8, 9, 12, 13, 15, 17, 27, 19, 20, 21, 23, 16, 14, 6, 10, 11, 24];
const SEVERITY = [8, 4, 2, 1];

const stripJSONC = text => {
  let out = '', i = 0, inString = false;
  while (i < text.length) {
    const c = text[i];
    if (inString) { out += c; if (c === '\\') { out += text[i + 1] || ''; i++; } else if (c === '"') inString = false; i++; continue; }
    if (c === '"') { inString = true; out += c; i++; }
    else if (c === '/' && text[i + 1] === '/') { while (i < text.length && text[i] !== '\n') i++; }
    else if (c === '/' && text[i + 1] === '*') { i += 2; while (i < text.length && !(text[i] === '*' && text[i + 1] === '/')) i++; i += 2; }
    else { out += c; i++; }
  }
  return out.replace(/,(\s*[}\]])/g, '$1');
};
const readJSONC = file => { try { return JSON.parse(stripJSONC(fs.readFileSync(file, 'utf8').replace(/^﻿/, ''))); } catch (e) { return undefined; } };

const mRange = r => ({ startLineNumber: r.start.line + 1, startColumn: r.start.character + 1, endLineNumber: r.end.line + 1, endColumn: r.end.character + 1 });
const vRange = r => new Range(r.startLineNumber - 1, r.startColumn - 1, r.endLineNumber - 1, r.endColumn - 1);
const vPos = p => new Position(p.lineNumber - 1, p.column - 1);
const asRange = r => r instanceof Range ? r : new Range(r.start.line, r.start.character, r.end.line, r.end.character);
const markdown = x => {
  if (x === undefined || x === null) return undefined;
  if (typeof x === 'string') return { value: x };
  if (x.language) return { value: '```' + x.language + '\n' + x.value + '\n```' };
  return { value: x.value || '' };
};
const toCommand = c => c && typeof c === 'object' ? { id: c.command, title: c.title || '', arguments: c.arguments } : undefined;
const typeDefault = t => ({ boolean: false, integer: 0, number: 0, string: '', array: [], object: {} })[Array.isArray(t) ? t[0] : t] ?? null;

class Host {
  constructor(rpc) {
    this.rpc = rpc;
    this.root = ''; this.rootHash = 'none'; this.storageRoot = path.join(require('os').tmpdir(), 'gitwolf-exthost');
    this.appRoot = ''; this.machineId = crypto.randomBytes(16).toString('hex'); this.sessionId = crypto.randomBytes(8).toString('hex');
    this.extensions = new Map(); this.documents = new Map(); this.providers = new Map(); this.commands = new Map();
    this.collections = new Map(); this.cancellations = new Map(); this.nextHandle = 1;
    this.events = { config: new EventEmitter(), open: new EventEmitter(), close: new EventEmitter(), change: new EventEmitter(),
      save: new EventEmitter(), willSave: new EventEmitter(), diagnostics: new EventEmitter() };
    this.defaults = { 'telemetry.telemetryLevel': 'off', 'redhat.telemetry.enabled': false, 'http.proxy': '', 'http.proxyStrictSSL': true, 'editor.tabSize': 4, 'editor.insertSpaces': true };
    this.userSettingsFile = ''; this.merged = {}; this.overrides = {};
    this.workspaceMatches = null;
  }

  // ---- state reporting
  setState(ext, state, error) {
    ext.state = state; ext.error = error;
    this.rpc.notify('extension/state', { id: ext.id, state, error: error || null });
  }
  unsupported(ext, api) {
    if (!ext.unsupported) ext.unsupported = new Set();
    if (ext.unsupported.has(api)) return;
    ext.unsupported.add(api);
    this.rpc.notify('extension/unsupported', { id: ext.id, api });
  }
  log(text) { this.rpc.notify('host/log', { text }); }

  // ---- extensions
  addExtension(info) {
    const id = info.id.toLowerCase();
    if (this.extensions.has(id)) return;
    let pkg;
    try { pkg = JSON.parse(fs.readFileSync(path.join(info.path, 'package.json'), 'utf8').replace(/^﻿/, '')); } catch (e) { return; }
    const ext = { id, path: path.resolve(info.path), pkg, state: 'inactive', error: undefined, exports: undefined, module: undefined, unsupported: new Set(), activating: null, api: null, subscriptions: [] };
    const contributes = pkg.contributes || {};
    ext.events = new Set(pkg.activationEvents || []);
    for (const l of contributes.languages || []) ext.events.add('onLanguage:' + l.id);
    for (const c of contributes.commands || []) ext.events.add('onCommand:' + c.command);
    ext.api = {
      id: pkg.publisher + '.' + pkg.name, extensionUri: Uri.file(ext.path), extensionPath: ext.path, packageJSON: pkg, extensionKind: 1,
      get isActive() { return ext.state === 'active'; }, get exports() { return ext.exports; },
      activate: () => this.activate(ext).then(() => ext.exports),
    };
    this.extensions.set(id, ext);
    this.addConfigurationDefaults(pkg);
    this.setState(ext, 'inactive');
    for (const doc of this.documents.values()) this.activateForLanguage(doc.languageId);
    this.rebuildConfiguration(false);
    this.triggerStartup(ext);
  }

  addConfigurationDefaults(pkg) {
    const contributes = pkg.contributes || {};
    const blocks = [].concat(contributes.configuration || []);
    for (const block of blocks) {
      for (const [key, spec] of Object.entries((block && block.properties) || {})) {
        this.defaults[key] = spec.default !== undefined ? spec.default : typeDefault(spec.type);
      }
    }
  }

  triggerStartup(ext) {
    if (ext.events.has('*') || ext.events.has('onStartupFinished')) return setImmediate(() => this.activate(ext));
    const patterns = [...ext.events].filter(e => e.startsWith('workspaceContains:')).map(e => e.slice('workspaceContains:'.length));
    if (patterns.length && this.root && this.workspaceHas(patterns)) setImmediate(() => this.activate(ext));
  }

  workspaceHas(patterns) {
    let seen = 0;
    const walk = (dir, rel, depth) => {
      let entries;
      try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch (e) { return false; }
      for (const e of entries) {
        if (++seen > 20000) return false;
        const r = rel ? rel + '/' + e.name : e.name;
        if (patterns.some(p => matches(p, r) || (!p.includes('/') && matches(p, e.name)) || matches(p.startsWith('**/') ? p : '**/' + p, r))) return true;
        if (e.isDirectory() && depth < 5 && e.name !== 'node_modules' && e.name !== '.git') { if (walk(path.join(dir, e.name), r, depth + 1)) return true; }
      }
      return false;
    };
    return walk(this.root, '', 0);
  }

  activateForLanguage(languageId) {
    for (const ext of this.extensions.values()) if (ext.state === 'inactive' && ext.events.has('onLanguage:' + languageId)) this.activate(ext);
  }

  activate(ext) {
    if (ext.activating) return ext.activating;
    if (ext.state === 'active') return Promise.resolve();
    ext.activating = (async () => {
      this.setState(ext, 'activating');
      try {
        if (!ext.pkg.main) throw new Error('This extension has no main entry point');
        const main = path.resolve(ext.path, ext.pkg.main.endsWith('.js') || ext.pkg.main.includes('.') ? ext.pkg.main : ext.pkg.main + '.js');
        if (!main.startsWith(ext.path + path.sep)) throw new Error('The main entry point is outside the extension folder');
        ext.vscode = createApi(this, ext);
        ext.context = createContext(this, ext);
        ext.module = require(fs.existsSync(main) ? main : main.replace(/\.js$/, ''));
        if (ext.module && typeof ext.module.activate === 'function') ext.exports = await ext.module.activate(ext.context);
        this.setState(ext, 'active');
      } catch (e) {
        ext.activating = null;
        this.setState(ext, 'failed', String((e && e.message) || e));
        this.log(`activation of ${ext.id} failed: ${(e && e.stack) || e}`);
      }
    })();
    return ext.activating;
  }

  extensionFor(filename) {
    let best;
    for (const ext of this.extensions.values()) {
      if (filename && filename.startsWith(ext.path + path.sep) && (!best || ext.path.length > best.path.length)) best = ext;
    }
    return best;
  }

  // ---- configuration
  rebuildConfiguration(fire = true) {
    const user = this.userSettingsFile ? readJSONC(this.userSettingsFile) || {} : {};
    const workspace = this.root ? readJSONC(path.join(this.root, '.vscode', 'settings.json')) || {} : {};
    const next = Object.assign({}, this.defaults, user, workspace, this.overrides);
    const changed = new Set();
    for (const k of new Set([...Object.keys(this.merged), ...Object.keys(next)])) if (JSON.stringify(this.merged[k]) !== JSON.stringify(next[k])) changed.add(k);
    this.merged = next;
    if (fire && changed.size) this.fireConfigurationChange(changed);
  }
  fireConfigurationChange(changed) {
    this.events.config.fire({ affectsConfiguration: (section) => [...changed].some(k => k === section || k.startsWith(section + '.') || section.startsWith(k + '.')) });
  }
  configValue(full) {
    if (full in this.merged) return this.merged[full];
    const prefix = full + '.';
    let found;
    for (const [k, v] of Object.entries(this.merged)) {
      if (!k.startsWith(prefix)) continue;
      found = found || {};
      let target = found; const parts = k.slice(prefix.length).split('.');
      parts.slice(0, -1).forEach(p => { target = (target[p] = target[p] && typeof target[p] === 'object' ? target[p] : {}); });
      target[parts[parts.length - 1]] = v;
    }
    return found;
  }
  configuration(section) {
    const prefix = section ? section + '.' : '';
    const host = this;
    const config = {
      get: (key, fallback) => { const v = host.configValue(prefix + key); return v === undefined ? fallback : v; },
      has: key => host.configValue(prefix + key) !== undefined,
      inspect: key => ({ key: prefix + key, defaultValue: host.defaults[prefix + key], globalValue: undefined, workspaceValue: host.merged[prefix + key] }),
      update: (key, value) => { host.overrides[prefix + key] = value; host.rebuildConfiguration(true); return Promise.resolve(); },
    };
    const own = this.configValue(section || '');
    if (section && own && typeof own === 'object') for (const [k, v] of Object.entries(own)) if (!(k in config)) config[k] = v;
    return config;
  }

  // ---- documents
  languageIds() {
    const ids = new Set();
    for (const ext of this.extensions.values()) for (const l of (ext.pkg.contributes || {}).languages || []) ids.add(l.id);
    for (const d of this.documents.values()) ids.add(d.languageId);
    return [...ids];
  }
  languageForPath(file) {
    const name = path.basename(file), ext = path.extname(file).toLowerCase();
    for (const e of this.extensions.values()) for (const l of (e.pkg.contributes || {}).languages || []) {
      if ((l.filenames || []).includes(name) || (l.extensions || []).map(x => x.toLowerCase()).includes(ext)) return l.id;
    }
    return 'plaintext';
  }
  createDocument(uri, languageId, version, text) { return new TextDocument(uri, languageId, version, text); }
  key(uri) { return Uri.parse(uri).toString(); }

  openDocument({ uri, languageId, version, text }) {
    const u = Uri.parse(uri), k = u.toString();
    const existing = this.documents.get(k);
    if (existing) { existing.setText(text); existing.version = version; return; }
    const doc = this.createDocument(u, languageId, version, text);
    this.documents.set(k, doc);
    this.events.open.fire(doc);
    this.activateForLanguage(languageId);
  }
  closeDocument({ uri }) {
    const k = this.key(uri), doc = this.documents.get(k);
    if (!doc) return;
    this.documents.delete(k);
    doc.isClosed = true;
    this.events.close.fire(doc);
  }
  changeDocument({ uri, version, changes }) {
    const doc = this.documents.get(this.key(uri));
    if (!doc) return;
    const contentChanges = [];
    for (const c of changes) {
      const range = vRange(c.range);
      doc.replace(c.rangeOffset, c.rangeLength, c.text);
      contentChanges.push({ range, rangeOffset: c.rangeOffset, rangeLength: c.rangeLength, text: c.text });
    }
    doc.version = version;
    doc.isDirty = true;
    this.events.change.fire({ document: doc, contentChanges, reason: undefined });
  }
  saveDocument({ uri }) {
    const doc = this.documents.get(this.key(uri));
    if (!doc) return;
    doc.isDirty = false;
    this.events.save.fire(doc);
  }
  changeLanguage({ uri, languageId }) {
    const doc = this.documents.get(this.key(uri));
    if (!doc || doc.languageId === languageId) return;
    this.events.close.fire(doc);
    doc.languageId = languageId;
    this.events.open.fire(doc);
    this.activateForLanguage(languageId);
  }

  // ---- commands
  registerCommand(ext, id, fn) {
    if (this.commands.has(id)) throw new Error(`command '${id}' already exists`);
    this.commands.set(id, { fn, ext });
    this.rpc.notify('commands/register', { id, extensionId: ext.id });
    return new Disposable(() => { this.commands.delete(id); this.rpc.notify('commands/unregister', { id }); });
  }
  async executeCommand(ext, id, args) {
    let entry = this.commands.get(id);
    if (!entry) {
      for (const e of this.extensions.values()) if (e.state === 'inactive' && e.events.has('onCommand:' + id)) { await this.activate(e); break; }
      entry = this.commands.get(id);
    }
    if (entry) return entry.fn(...args);
    if (id === 'setContext' || id === 'workbench.action.reloadWindow') return undefined;
    if (ext) this.unsupported(ext, `commands.executeCommand('${id}')`);
    return undefined;
  }

  // ---- diagnostics
  toMarker(d) {
    const code = d.code && typeof d.code === 'object' ? d.code.value : d.code;
    return Object.assign({ severity: SEVERITY[d.severity === undefined ? 0 : d.severity] || 8, message: d.message, source: d.source,
      code: code === undefined ? undefined : String(code), tags: (d.tags || []).filter(t => t === 1 || t === 2) },
      mRange(asRange(d.range)),
      d.relatedInformation && d.relatedInformation.length ? { relatedInformation: d.relatedInformation.map(r => Object.assign({ resource: r.location.uri.toString(), message: r.message }, mRange(asRange(r.location.range)))) } : {});
  }
  createDiagnosticCollection(ext, name) {
    const owner = `${ext.id}/${name}`;
    const store = new Map();
    const push = uri => this.rpc.notify('diagnostics/set', { owner, uri: uri.toString(), markers: (store.get(uri.toString()) || { diagnostics: [] }).diagnostics.map(d => this.toMarker(d)) });
    const fireChange = uris => this.events.diagnostics.fire({ uris });
    const collection = {
      name,
      set: (a, b) => {
        if (Array.isArray(a)) { for (const [uri, diags] of a) { if (diags === undefined) store.delete(uri.toString()); else store.set(uri.toString(), { uri, diagnostics: diags }); push(uri); } fireChange(a.map(e => e[0])); }
        else { if (b === undefined) store.delete(a.toString()); else store.set(a.toString(), { uri: a, diagnostics: b }); push(a); fireChange([a]); }
      },
      delete: uri => { store.delete(uri.toString()); push(uri); fireChange([uri]); },
      clear: () => { const uris = [...store.values()].map(e => e.uri); store.clear(); uris.forEach(push); fireChange(uris); },
      forEach: (cb, thisArg) => store.forEach(e => cb.call(thisArg, e.uri, e.diagnostics, collection)),
      get: uri => (store.get(uri.toString()) || {}).diagnostics,
      has: uri => store.has(uri.toString()),
      dispose: () => { collection.clear(); this.collections.delete(owner); },
      _store: store,
    };
    this.collections.set(owner, collection);
    return collection;
  }
  getDiagnostics(uri) {
    if (uri) { const all = []; this.collections.forEach(c => { const d = c.get(uri); if (d) all.push(...d); }); return all; }
    const result = [];
    this.collections.forEach(c => c.forEach((u, d) => result.push([u, d])));
    return result;
  }
  diagnosticFromMarker(doc, m) {
    const range = vRange(m);
    const code = m.code && typeof m.code === 'object' ? m.code.value : m.code;
    for (const c of this.collections.values()) {
      for (const d of c.get(doc.uri) || []) {
        const dc = d.code && typeof d.code === 'object' ? d.code.value : d.code;
        if (d.message === m.message && String(dc ?? '') === String(code ?? '') && asRange(d.range).isEqual(range)) return d;
      }
    }
    const d = new types.Diagnostic(range, m.message, SEVERITY.indexOf(m.severity) >= 0 ? SEVERITY.indexOf(m.severity) : 0);
    d.source = m.source; d.code = code;
    return d;
  }

  // ---- providers
  registerProvider(ext, kind, selector, provider, extra) {
    const handle = this.nextHandle++;
    const filters = selectorFilters(selector);
    const languages = filters.some(f => !f.language || f.language === '*') ? ['*'] : [...new Set(filters.map(f => f.language))];
    this.providers.set(handle, { kind, selector, provider, ext, items: new Map(), nextItem: 1 });
    this.rpc.notify('languages/register', Object.assign({ handle, kind, languages, extensionId: ext.id }, extra));
    return new Disposable(() => { this.providers.delete(handle); this.rpc.notify('languages/unregister', { handle }); });
  }

  async invoke(p) {
    const entry = this.providers.get(p.handle);
    if (!entry) return null;
    const doc = this.documents.get(this.key(p.uri));
    if (!doc || !matchSelector(this, entry.selector, doc)) return null;
    const source = new CancellationTokenSource();
    if (p.requestId) this.cancellations.set(p.requestId, source);
    try {
      return await this.callProvider(entry, p, doc, source.token);
    } finally {
      if (p.requestId) this.cancellations.delete(p.requestId);
      source.dispose();
    }
  }

  async callProvider(entry, p, doc, token) {
    const { provider, kind } = entry;
    const position = p.position ? vPos(p.position) : undefined;
    switch (kind) {
      case 'completion': {
        if (p.method === 'resolve') {
          const original = entry.items.get(p.itemId);
          if (!original || !provider.resolveCompletionItem) return null;
          const resolved = (await provider.resolveCompletionItem(original, token)) || original;
          return this.toCompletion(entry, resolved, doc, p.itemId);
        }
        entry.items.clear(); entry.nextItem = 1;
        const ctx = { triggerKind: p.context && p.context.triggerKind !== undefined ? p.context.triggerKind : 0, triggerCharacter: p.context && p.context.triggerCharacter };
        const result = await provider.provideCompletionItems(doc, position, token, ctx);
        if (!result) return null;
        const items = Array.isArray(result) ? result : result.items;
        return { suggestions: items.map(i => this.toCompletion(entry, i, doc)), incomplete: !Array.isArray(result) && !!result.isIncomplete };
      }
      case 'hover': {
        const h = await provider.provideHover(doc, position, token);
        if (!h) return null;
        const contents = (Array.isArray(h.contents) ? h.contents : [h.contents]).map(markdown).filter(Boolean);
        return { contents, range: h.range ? mRange(asRange(h.range)) : undefined };
      }
      case 'definition': case 'declaration': case 'typeDefinition': case 'implementation': {
        const method = { definition: 'provideDefinition', declaration: 'provideDeclaration', typeDefinition: 'provideTypeDefinition', implementation: 'provideImplementation' }[kind];
        return this.toLocations(await provider[method](doc, position, token));
      }
      case 'references':
        return this.toLocations(await provider.provideReferences(doc, position, { includeDeclaration: !!(p.context && p.context.includeDeclaration) }, token));
      case 'documentSymbol': {
        const symbols = await provider.provideDocumentSymbols(doc, token);
        if (!symbols) return null;
        const convert = s => s.location
          ? { name: s.name, detail: s.containerName || '', kind: s.kind, tags: [], range: mRange(asRange(s.location.range)), selectionRange: mRange(asRange(s.location.range)) }
          : { name: s.name, detail: s.detail || '', kind: s.kind, tags: s.tags || [], range: mRange(asRange(s.range)), selectionRange: mRange(asRange(s.selectionRange)), children: (s.children || []).map(convert) };
        return symbols.map(convert);
      }
      case 'documentFormatting': case 'documentRangeFormatting': {
        const options = p.options || { tabSize: 4, insertSpaces: true };
        const edits = kind === 'documentFormatting'
          ? await provider.provideDocumentFormattingEdits(doc, options, token)
          : await provider.provideDocumentRangeFormattingEdits(doc, vRange(p.range), options, token);
        return (edits || []).map(e => ({ range: mRange(asRange(e.range)), text: e.newText }));
      }
      case 'codeAction': {
        const markers = (p.context && p.context.markers) || [];
        const context = { diagnostics: markers.map(m => this.diagnosticFromMarker(doc, m)), only: p.context && p.context.only ? new types.CodeActionKind(p.context.only) : undefined, triggerKind: (p.context && p.context.trigger) || 1 };
        const actions = await provider.provideCodeActions(doc, vRange(p.range), context, token);
        return (actions || []).map(a => this.toCodeAction(a));
      }
      default: return null;
    }
  }

  toCompletion(entry, item, doc, id) {
    id = id || entry.nextItem++;
    entry.items.set(id, item);
    const label = item.label;
    let insert = item.insertText !== undefined ? item.insertText : typeof label === 'string' ? label : label.label, rules = 0;
    if (insert && typeof insert === 'object') { insert = insert.value; rules = 4; }
    let range = item.range;
    let text = item.textEdit;
    if (text && !range) { range = text.range; if (item.insertText === undefined) insert = text.newText; }
    if (range && range.inserting) range = range.replacing;
    return {
      id, label: typeof label === 'string' ? label : { label: label.label, detail: label.detail, description: label.description },
      kind: VS_TO_MONACO_KIND[item.kind === undefined ? 0 : item.kind] ?? 18, insertText: insert, insertTextRules: rules,
      range: range ? mRange(asRange(range)) : null, filterText: item.filterText, sortText: item.sortText, preselect: item.preselect,
      detail: item.detail, documentation: markdown(item.documentation), commitCharacters: item.commitCharacters,
      additionalTextEdits: (item.additionalTextEdits || []).map(e => ({ range: mRange(asRange(e.range)), text: e.newText })),
      command: toCommand(item.command), tags: (item.tags || []).filter(t => t === 1),
    };
  }

  toLocations(result) {
    if (!result) return null;
    return (Array.isArray(result) ? result : [result]).map(l => l.targetUri
      ? { uri: l.targetUri.toString(), range: mRange(asRange(l.targetSelectionRange || l.targetRange)) }
      : { uri: l.uri.toString(), range: mRange(asRange(l.range)) });
  }

  toCodeAction(a) {
    if (typeof a.command === 'string') return { title: a.title, command: { id: a.command, title: a.title, arguments: a.arguments } };
    const out = { title: a.title, kind: a.kind && a.kind.value, isPreferred: a.isPreferred, command: toCommand(a.command), disabled: a.disabled && a.disabled.reason };
    if (a.diagnostics) out.markers = a.diagnostics.map(d => this.toMarker(d));
    if (a.edit) {
      out.edit = { edits: [] };
      for (const [uri, edits] of a.edit.entries()) for (const e of edits) out.edit.edits.push({ resource: uri.toString(), textEdit: { range: mRange(asRange(e.range)), text: e.newText } });
    }
    return out;
  }

  describe() {
    return {
      extensions: [...this.extensions.values()].map(e => ({ id: e.id, state: e.state, error: e.error || null, unsupported: [...e.unsupported] })),
      providers: [...this.providers.entries()].map(([handle, p]) => ({ handle, kind: p.kind, extensionId: p.ext.id })),
      commands: [...this.commands.keys()],
      documents: [...this.documents.keys()],
    };
  }
}

function main() {
  const rpc = new Rpc(process.stdin, line => writeProtocol(line));
  const host = new Host(rpc);

  // `require('vscode')` from inside an extension resolves to that extension's own shim.
  const originalLoad = Module._load;
  Module._load = function (request, parent, isMain) {
    if (request === 'vscode') {
      const ext = host.extensionFor(parent && parent.filename);
      if (ext) { if (!ext.vscode) ext.vscode = createApi(host, ext); return ext.vscode; }
    }
    return originalLoad.apply(this, arguments);
  };

  process.on('uncaughtException', e => host.log('uncaught exception: ' + ((e && e.stack) || e)));
  process.on('unhandledRejection', e => host.log('unhandled rejection: ' + ((e && e.stack) || e)));
  rpc.onClose = () => process.exit(0);

  rpc.onRequest('initialize', params => {
    host.root = params.root ? path.resolve(params.root) : '';
    host.rootHash = crypto.createHash('sha256').update(host.root).digest('hex').slice(0, 16);
    if (params.storageRoot) host.storageRoot = params.storageRoot;
    host.appRoot = params.appRoot || '';
    host.userSettingsFile = params.userSettings || '';
    host.rebuildConfiguration(false);
    for (const e of params.extensions || []) host.addExtension(e);
    return { pid: process.pid, node: process.version };
  });
  rpc.onRequest('extension/add', p => { host.addExtension(p); return true; });
  rpc.onRequest('provider/invoke', p => host.invoke(p));
  rpc.onNotification('provider/cancel', p => { const s = host.cancellations.get(p.requestId); if (s) s.cancel(); });
  rpc.onRequest('command/execute', p => host.executeCommand(null, p.id, p.args || []));
  rpc.onRequest('debug/state', () => host.describe());
  rpc.onRequest('shutdown', () => { setTimeout(() => process.exit(0), 50); return true; });
  rpc.onNotification('document/open', p => host.openDocument(p));
  rpc.onNotification('document/change', p => host.changeDocument(p));
  rpc.onNotification('document/close', p => host.closeDocument(p));
  rpc.onNotification('document/save', p => host.saveDocument(p));
  rpc.onNotification('document/language', p => host.changeLanguage(p));
  rpc.onNotification('config/reload', () => host.rebuildConfiguration(true));
}

main();
