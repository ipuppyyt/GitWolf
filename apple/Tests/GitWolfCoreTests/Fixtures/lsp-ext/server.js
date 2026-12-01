// A very small language server: diagnostics for FIXME, completion, hover, definition. Speaks LSP over stdio.
let buffer = Buffer.alloc(0);
const docs = new Map();
const send = message => { const body = Buffer.from(JSON.stringify(message)); process.stdout.write(`Content-Length: ${body.length}\r\n\r\n`); process.stdout.write(body); };
const diagnose = (uri, text) => {
  const diagnostics = [];
  text.split('\n').forEach((line, i) => { const c = line.indexOf('FIXME'); if (c >= 0) diagnostics.push({ range: { start: { line: i, character: c }, end: { line: i, character: c + 5 } }, severity: 1, source: 'fixture-lsp', message: 'FIXME found' }); });
  send({ jsonrpc: '2.0', method: 'textDocument/publishDiagnostics', params: { uri, diagnostics } });
};
const handle = message => {
  const { id, method, params } = message;
  if (method === 'initialize') send({ jsonrpc: '2.0', id, result: { capabilities: { textDocumentSync: 1, completionProvider: {}, hoverProvider: true, definitionProvider: true } } });
  else if (method === 'textDocument/didOpen') { docs.set(params.textDocument.uri, params.textDocument.text); diagnose(params.textDocument.uri, params.textDocument.text); }
  else if (method === 'textDocument/didChange') { const text = params.contentChanges[params.contentChanges.length - 1].text; docs.set(params.textDocument.uri, text); diagnose(params.textDocument.uri, text); }
  else if (method === 'textDocument/completion') send({ jsonrpc: '2.0', id, result: [{ label: 'serverItem', kind: 6, detail: 'from server' }] });
  else if (method === 'textDocument/hover') send({ jsonrpc: '2.0', id, result: { contents: { kind: 'markdown', value: 'hover from server' } } });
  else if (method === 'textDocument/definition') send({ jsonrpc: '2.0', id, result: { uri: params.textDocument.uri, range: { start: { line: 0, character: 0 }, end: { line: 0, character: 1 } } } });
  else if (method === 'shutdown') send({ jsonrpc: '2.0', id, result: null });
  else if (method === 'exit') process.exit(0);
  else if (id !== undefined) send({ jsonrpc: '2.0', id, result: null });
};
process.stdin.on('data', chunk => {
  buffer = Buffer.concat([buffer, chunk]);
  for (;;) {
    const header = buffer.indexOf('\r\n\r\n');
    if (header < 0) return;
    const length = Number(/Content-Length: (\d+)/i.exec(buffer.slice(0, header).toString())[1]);
    if (buffer.length < header + 4 + length) return;
    const body = buffer.slice(header + 4, header + 4 + length).toString();
    buffer = buffer.slice(header + 4 + length);
    handle(JSON.parse(body));
  }
});
