'use strict';
// Value types and enums of the `vscode` module.

const enumOf = (names, start = 0) => { const o = {}; names.forEach((n, i) => { o[n] = i + start; o[i + start] = n; }); return o; };

class Disposable {
  constructor(callOnDispose) { this._fn = callOnDispose; }
  dispose() { const fn = this._fn; this._fn = undefined; if (fn) fn(); }
  static from(...items) { return new Disposable(() => items.forEach(i => i && i.dispose && i.dispose())); }
}

class EventEmitter {
  constructor() { this._listeners = []; this._event = undefined; }
  get event() {
    if (!this._event) {
      this._event = (listener, thisArgs, disposables) => {
        const entry = thisArgs ? listener.bind(thisArgs) : listener;
        this._listeners.push(entry);
        const d = new Disposable(() => { const i = this._listeners.indexOf(entry); if (i >= 0) this._listeners.splice(i, 1); });
        if (Array.isArray(disposables)) disposables.push(d);
        return d;
      };
    }
    return this._event;
  }
  fire(data) {
    for (const l of this._listeners.slice()) {
      try { l(data); } catch (e) { process.stderr.write('listener error: ' + (e && e.stack || e) + '\n'); }
    }
  }
  dispose() { this._listeners = []; }
}

class CancellationError extends Error { constructor() { super('Canceled'); this.name = 'Canceled'; } }

class CancellationTokenSource {
  constructor() {
    this._emitter = new EventEmitter();
    this._token = { isCancellationRequested: false, onCancellationRequested: this._emitter.event };
  }
  get token() { return this._token; }
  cancel() { if (!this._token.isCancellationRequested) { this._token.isCancellationRequested = true; this._emitter.fire(); } }
  dispose() { this._emitter.dispose(); }
}

const encodeSegment = s => encodeURIComponent(s).replace(/[!'()*]/g, c => '%' + c.charCodeAt(0).toString(16).toUpperCase());
const encodePath = p => p.split('/').map(encodeSegment).join('/');

class Uri {
  constructor(scheme, authority, path, query, fragment) {
    this.scheme = scheme || 'file'; this.authority = authority || ''; this.path = path || '';
    this.query = query || ''; this.fragment = fragment || '';
  }
  static parse(value) {
    const m = /^([a-zA-Z][a-zA-Z0-9+.-]*):(?:\/\/([^/?#]*))?([^?#]*)(?:\?([^#]*))?(?:#(.*))?$/.exec(String(value));
    if (!m) return new Uri('file', '', String(value), '', '');
    const dec = s => { try { return decodeURIComponent(s || ''); } catch (e) { return s || ''; } };
    return new Uri(m[1], dec(m[2]), dec(m[3]), dec(m[4]), dec(m[5]));
  }
  static file(path) { return new Uri('file', '', path.startsWith('/') ? path : '/' + path, '', ''); }
  static from(c) { return new Uri(c.scheme, c.authority, c.path, c.query, c.fragment); }
  static joinPath(base, ...parts) {
    const path = require('path').posix.join(base.path, ...parts);
    return base.with({ path });
  }
  get fsPath() { return this.path; }
  with(c) {
    return new Uri(c.scheme !== undefined ? c.scheme : this.scheme, c.authority !== undefined ? c.authority : this.authority,
      c.path !== undefined ? c.path : this.path, c.query !== undefined ? c.query : this.query, c.fragment !== undefined ? c.fragment : this.fragment);
  }
  toString() {
    let out = this.scheme + ':';
    if (this.authority || this.scheme === 'file') out += '//' + encodeURIComponent(this.authority).replace(/%3A/g, ':').replace(/%40/g, '@');
    out += encodePath(this.path);
    if (this.query) out += '?' + encodeURIComponent(this.query);
    if (this.fragment) out += '#' + encodeURIComponent(this.fragment);
    return out;
  }
  toJSON() { return { $mid: 1, fsPath: this.fsPath, external: this.toString(), path: this.path, scheme: this.scheme, authority: this.authority || undefined, query: this.query || undefined, fragment: this.fragment || undefined }; }
}

class Position {
  constructor(line, character) { this.line = line; this.character = character; }
  isBefore(o) { return this.compareTo(o) < 0; }
  isBeforeOrEqual(o) { return this.compareTo(o) <= 0; }
  isAfter(o) { return this.compareTo(o) > 0; }
  isAfterOrEqual(o) { return this.compareTo(o) >= 0; }
  isEqual(o) { return this.compareTo(o) === 0; }
  compareTo(o) { return this.line !== o.line ? this.line - o.line : this.character - o.character; }
  translate(a, b) {
    const dl = typeof a === 'object' ? (a.lineDelta || 0) : (a || 0), dc = typeof a === 'object' ? (a.characterDelta || 0) : (b || 0);
    return new Position(this.line + dl, this.character + dc);
  }
  with(a, b) { return typeof a === 'object' ? new Position(a.line !== undefined ? a.line : this.line, a.character !== undefined ? a.character : this.character) : new Position(a !== undefined ? a : this.line, b !== undefined ? b : this.character); }
}

class Range {
  constructor(a, b, c, d) {
    let s, e;
    if (typeof a === 'number') { s = new Position(a, b); e = new Position(c, d); } else { s = a; e = b; }
    if (s.compareTo(e) > 0) { const t = s; s = e; e = t; }
    this.start = s; this.end = e;
  }
  get isEmpty() { return this.start.isEqual(this.end); }
  get isSingleLine() { return this.start.line === this.end.line; }
  contains(x) { return x instanceof Range ? this.contains(x.start) && this.contains(x.end) : x.isAfterOrEqual(this.start) && x.isBeforeOrEqual(this.end); }
  isEqual(o) { return this.start.isEqual(o.start) && this.end.isEqual(o.end); }
  intersection(o) {
    const s = this.start.isAfter(o.start) ? this.start : o.start, e = this.end.isBefore(o.end) ? this.end : o.end;
    return s.isAfter(e) ? undefined : new Range(s, e);
  }
  union(o) { return new Range(this.start.isBefore(o.start) ? this.start : o.start, this.end.isAfter(o.end) ? this.end : o.end); }
  with(a, b) {
    if (a && a.start === undefined && a.end === undefined && !(a instanceof Position)) a = undefined;
    const s = a instanceof Position ? a : (a && a.start) || this.start;
    const e = b instanceof Position ? b : (a && a.end) || this.end;
    return new Range(s, e);
  }
}

class Selection extends Range {
  constructor(a, b, c, d) {
    super(a, b, c, d);
    const anchor = typeof a === 'number' ? new Position(a, b) : a, active = typeof a === 'number' ? new Position(c, d) : b;
    this.anchor = anchor; this.active = active;
  }
  get isReversed() { return this.anchor.isAfter(this.active); }
}

class Location { constructor(uri, range) { this.uri = uri; this.range = range instanceof Position ? new Range(range, range) : range; } }

const DiagnosticSeverity = enumOf(['Error', 'Warning', 'Information', 'Hint']);
const DiagnosticTag = { Unnecessary: 1, Deprecated: 2, 1: 'Unnecessary', 2: 'Deprecated' };
class DiagnosticRelatedInformation { constructor(location, message) { this.location = location; this.message = message; } }
class Diagnostic {
  constructor(range, message, severity) { this.range = range; this.message = message; this.severity = severity === undefined ? 0 : severity; }
}

const CompletionItemKind = enumOf(['Text', 'Method', 'Function', 'Constructor', 'Field', 'Variable', 'Class', 'Interface', 'Module', 'Property',
  'Unit', 'Value', 'Enum', 'Keyword', 'Snippet', 'Color', 'File', 'Reference', 'Folder', 'EnumMember', 'Constant', 'Struct', 'Event', 'Operator', 'TypeParameter']);
const CompletionItemTag = { Deprecated: 1, 1: 'Deprecated' };
const CompletionTriggerKind = enumOf(['Invoke', 'TriggerCharacter', 'TriggerForIncompleteCompletions']);
class CompletionItem { constructor(label, kind) { this.label = label; this.kind = kind; } }
class CompletionList { constructor(items, isIncomplete) { this.items = items || []; this.isIncomplete = !!isIncomplete; } }

class MarkdownString {
  constructor(value, supportThemeIcons) { this.value = value || ''; this.supportThemeIcons = supportThemeIcons; this.isTrusted = false; }
  appendText(t) { this.value += t.replace(/[\\`*_{}[\]()#+\-.!]/g, '\\$&'); return this; }
  appendMarkdown(t) { this.value += t; return this; }
  appendCodeblock(code, lang) { this.value += '\n```' + (lang || '') + '\n' + code + '\n```\n'; return this; }
}
class SnippetString { constructor(value) { this.value = value || ''; } appendText(t) { this.value += t.replace(/[$}\\]/g, '\\$&'); return this; } }

class Hover { constructor(contents, range) { this.contents = Array.isArray(contents) ? contents : [contents]; this.range = range; } }

class TextEdit {
  constructor(range, newText) { this.range = range; this.newText = newText; }
  static replace(range, text) { return new TextEdit(range, text); }
  static insert(pos, text) { return new TextEdit(new Range(pos, pos), text); }
  static delete(range) { return new TextEdit(range, ''); }
}

class WorkspaceEdit {
  constructor() { this._edits = []; }
  get size() { return this._edits.length; }
  replace(uri, range, text) { this._edits.push({ uri, edit: new TextEdit(range, text) }); }
  insert(uri, pos, text) { this.replace(uri, new Range(pos, pos), text); }
  delete(uri, range) { this.replace(uri, range, ''); }
  set(uri, edits) { edits.forEach(e => this._edits.push({ uri, edit: e })); }
  entries() { const m = new Map(); this._edits.forEach(e => { const k = e.uri.toString(); if (!m.has(k)) m.set(k, [e.uri, []]); m.get(k)[1].push(e.edit); }); return [...m.values()]; }
}

class CodeActionKind {
  constructor(value) { this.value = value; }
  append(part) { return new CodeActionKind(this.value ? this.value + '.' + part : part); }
  intersects(o) { return this.contains(o) || o.contains(this); }
  contains(o) { return this.value === o.value || o.value.startsWith(this.value + '.'); }
}
CodeActionKind.Empty = new CodeActionKind('');
CodeActionKind.QuickFix = new CodeActionKind('quickfix');
CodeActionKind.Refactor = new CodeActionKind('refactor');
CodeActionKind.RefactorExtract = new CodeActionKind('refactor.extract');
CodeActionKind.RefactorInline = new CodeActionKind('refactor.inline');
CodeActionKind.RefactorRewrite = new CodeActionKind('refactor.rewrite');
CodeActionKind.Source = new CodeActionKind('source');
CodeActionKind.SourceOrganizeImports = new CodeActionKind('source.organizeImports');
CodeActionKind.SourceFixAll = new CodeActionKind('source.fixAll');
CodeActionKind.Notebook = new CodeActionKind('notebook');
class CodeAction { constructor(title, kind) { this.title = title; this.kind = kind; } }
const CodeActionTriggerKind = { Invoke: 1, Automatic: 2, 1: 'Invoke', 2: 'Automatic' };

const SymbolKind = enumOf(['File', 'Module', 'Namespace', 'Package', 'Class', 'Method', 'Property', 'Field', 'Constructor', 'Enum', 'Interface',
  'Function', 'Variable', 'Constant', 'String', 'Number', 'Boolean', 'Array', 'Object', 'Key', 'Null', 'EnumMember', 'Struct', 'Event', 'Operator', 'TypeParameter']);
class DocumentSymbol { constructor(name, detail, kind, range, selectionRange) { Object.assign(this, { name, detail, kind, range, selectionRange, children: [] }); } }
class SymbolInformation { constructor(name, kind, containerName, location) { Object.assign(this, { name, kind, containerName, location }); } }
class DocumentLink { constructor(range, target) { this.range = range; this.target = target; } }

class RelativePattern {
  constructor(base, pattern) { this.baseUri = typeof base === 'string' ? Uri.file(base) : (base.uri || base); this.base = this.baseUri.fsPath; this.pattern = pattern; }
}
class ThemeColor { constructor(id) { this.id = id; } }
class ThemeIcon { constructor(id, color) { this.id = id; this.color = color; } }
class FileSystemError extends Error {
  constructor(message) { super(typeof message === 'string' ? message : 'FileSystemError'); this.code = 'Unknown'; }
  static FileNotFound(m) { const e = new FileSystemError(m); e.code = 'FileNotFound'; return e; }
  static FileExists(m) { const e = new FileSystemError(m); e.code = 'FileExists'; return e; }
  static NoPermissions(m) { const e = new FileSystemError(m); e.code = 'NoPermissions'; return e; }
  static Unavailable(m) { const e = new FileSystemError(m); e.code = 'Unavailable'; return e; }
  static FileNotADirectory(m) { const e = new FileSystemError(m); e.code = 'FileNotADirectory'; return e; }
  static FileIsADirectory(m) { const e = new FileSystemError(m); e.code = 'FileIsADirectory'; return e; }
}

module.exports = {
  Disposable, EventEmitter, CancellationError, CancellationTokenSource, Uri, Position, Range, Selection, Location,
  Diagnostic, DiagnosticSeverity, DiagnosticTag, DiagnosticRelatedInformation,
  CompletionItem, CompletionItemKind, CompletionItemTag, CompletionList, CompletionTriggerKind,
  MarkdownString, SnippetString, Hover, TextEdit, WorkspaceEdit, CodeAction, CodeActionKind, CodeActionTriggerKind,
  SymbolKind, DocumentSymbol, SymbolInformation, DocumentLink, RelativePattern, ThemeColor, ThemeIcon, FileSystemError,
  FileType: { Unknown: 0, File: 1, Directory: 2, SymbolicLink: 64 },
  FileChangeType: { Changed: 1, Created: 2, Deleted: 3 },
  StatusBarAlignment: { Left: 1, Right: 2 },
  ConfigurationTarget: { Global: 1, Workspace: 2, WorkspaceFolder: 3 },
  ProgressLocation: { SourceControl: 1, Window: 10, Notification: 15 },
  ViewColumn: { Active: -1, Beside: -2, One: 1, Two: 2, Three: 3 },
  EndOfLine: { LF: 1, CRLF: 2 },
  TextDocumentSaveReason: { Manual: 1, AfterDelay: 2, FocusOut: 3 },
  ExtensionMode: { Production: 1, Development: 2, Test: 3 },
  ExtensionKind: { UI: 1, Workspace: 2 },
  UIKind: { Desktop: 1, Web: 2 },
  TreeItemCollapsibleState: { None: 0, Collapsed: 1, Expanded: 2 },
  LogLevel: { Off: 0, Trace: 1, Debug: 2, Info: 3, Warning: 4, Error: 5 },
  QuickPickItemKind: { Separator: -1, Default: 0 },
  TextEditorRevealType: { Default: 0, InCenter: 1, InCenterIfOutsideViewport: 2, AtTop: 3 },
  OverviewRulerLane: { Left: 1, Center: 2, Right: 4, Full: 7 },
  DecorationRangeBehavior: { OpenOpen: 0, ClosedClosed: 1, OpenClosed: 2, ClosedOpen: 3 },
  InlayHintKind: { Type: 1, Parameter: 2 },
  SignatureHelpTriggerKind: { Invoke: 1, TriggerCharacter: 2, ContentChange: 3 },
};
