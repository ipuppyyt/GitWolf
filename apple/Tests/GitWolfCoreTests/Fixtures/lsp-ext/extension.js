// A hand-written minimal language client on top of the vscode API: spawns the server and bridges documents, diagnostics and providers.
const vscode = require('vscode');
const cp = require('child_process');
const path = require('path');

exports.activate = function (context) {
  const server = cp.spawn(process.execPath, [path.join(context.extensionPath, 'server.js')], { stdio: ['pipe', 'pipe', 'inherit'] });
  context.subscriptions.push({ dispose: () => server.kill() });
  let nextId = 1, buffer = Buffer.alloc(0);
  const pending = new Map();
  const diagnostics = vscode.languages.createDiagnosticCollection('fixture-lsp');
  const write = m => { const body = Buffer.from(JSON.stringify(m)); server.stdin.write(`Content-Length: ${body.length}\r\n\r\n`); server.stdin.write(body); };
  const request = (method, params) => new Promise(resolve => { const id = nextId++; pending.set(id, resolve); write({ jsonrpc: '2.0', id, method, params }); });
  server.stdout.on('data', chunk => {
    buffer = Buffer.concat([buffer, chunk]);
    for (;;) {
      const header = buffer.indexOf('\r\n\r\n');
      if (header < 0) return;
      const length = Number(/Content-Length: (\d+)/i.exec(buffer.slice(0, header).toString())[1]);
      if (buffer.length < header + 4 + length) return;
      const m = JSON.parse(buffer.slice(header + 4, header + 4 + length).toString());
      buffer = buffer.slice(header + 4 + length);
      if (m.id !== undefined && pending.has(m.id)) { pending.get(m.id)(m.result); pending.delete(m.id); }
      else if (m.method === 'textDocument/publishDiagnostics') {
        diagnostics.set(vscode.Uri.parse(m.params.uri), m.params.diagnostics.map(d => {
          const diag = new vscode.Diagnostic(new vscode.Range(d.range.start.line, d.range.start.character, d.range.end.line, d.range.end.character), d.message, d.severity - 1);
          diag.source = d.source; return diag;
        }));
      }
    }
  });
  const ready = request('initialize', { processId: process.pid, rootUri: null, capabilities: {} }).then(() => write({ jsonrpc: '2.0', method: 'initialized', params: {} }));
  const sync = doc => { if (doc.languageId === 'fixturelsp') ready.then(() => write({ jsonrpc: '2.0', method: 'textDocument/didOpen', params: { textDocument: { uri: doc.uri.toString(), languageId: doc.languageId, version: doc.version, text: doc.getText() } } })); };
  vscode.workspace.textDocuments.forEach(sync);
  context.subscriptions.push(vscode.workspace.onDidOpenTextDocument(sync));
  context.subscriptions.push(vscode.workspace.onDidChangeTextDocument(e => {
    if (e.document.languageId === 'fixturelsp') write({ jsonrpc: '2.0', method: 'textDocument/didChange', params: { textDocument: { uri: e.document.uri.toString(), version: e.document.version }, contentChanges: [{ text: e.document.getText() }] } });
  }));
  const position = p => ({ line: p.line, character: p.character });
  const params = (doc, pos) => ({ textDocument: { uri: doc.uri.toString() }, position: position(pos) });
  vscode.languages.registerCompletionItemProvider('fixturelsp', { async provideCompletionItems(doc, pos) {
    await ready; const result = await request('textDocument/completion', params(doc, pos));
    return result.map(i => { const item = new vscode.CompletionItem(i.label, i.kind - 1); item.detail = i.detail; return item; });
  } });
  vscode.languages.registerHoverProvider('fixturelsp', { async provideHover(doc, pos) {
    await ready; const r = await request('textDocument/hover', params(doc, pos));
    return new vscode.Hover(new vscode.MarkdownString(r.contents.value));
  } });
  vscode.languages.registerDefinitionProvider('fixturelsp', { async provideDefinition(doc, pos) {
    await ready; const r = await request('textDocument/definition', params(doc, pos));
    return new vscode.Location(vscode.Uri.parse(r.uri), new vscode.Range(r.range.start.line, r.range.start.character, r.range.end.line, r.range.end.character));
  } });
};
