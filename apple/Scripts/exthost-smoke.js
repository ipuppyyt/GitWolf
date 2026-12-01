#!/usr/bin/env node
// Runs one real extension (an unpacked .vsix folder) in the extension host and prints what it does:
// activation state, diagnostics, registered providers, unsupported API calls, a completion and a hover answer.
//
//   unzip -q some.vsix -d /tmp/ext && node Scripts/exthost-smoke.js /tmp/ext/extension <file to open> <language id>
//
// Example (Red Hat YAML language server, from Open VSX):
//   curl -sSL -o yaml.vsix https://open-vsx.org/api/redhat/vscode-yaml/latest/file/redhat.vscode-yaml-latest.vsix   (use a real version URL)
//   unzip -q yaml.vsix -d /tmp/yaml && node Scripts/exthost-smoke.js /tmp/yaml/extension ./sample.yaml yaml
//
// This executes the extension's code on your Mac, exactly like opening it in the IDE after "Trust and Run".
const { spawn } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const [extensionDir, file, languageId] = process.argv.slice(2);
if (!extensionDir || !file || !languageId) { console.error('usage: exthost-smoke.js <extension folder> <file> <language id>'); process.exit(2); }
const workspace = path.resolve(path.dirname(file));
const storage = fs.mkdtempSync(path.join(os.tmpdir(), 'gw-smoke-'));
const manifest = JSON.parse(fs.readFileSync(path.join(extensionDir, 'package.json'), 'utf8'));
const id = `${manifest.publisher}.${manifest.name}`;

// Same minimal environment the app gives the host: no tokens, no agents.
const child = spawn(process.execPath, [path.join(__dirname, '..', 'Resources', 'exthost', 'host.js')], {
  stdio: ['pipe', 'pipe', 'pipe'], cwd: workspace, env: { PATH: '/usr/bin:/bin', HOME: process.env.HOME, LANG: 'en_US.UTF-8' },
});
let buffer = '', nextId = 1;
const pending = new Map();
const send = m => child.stdin.write(JSON.stringify(m) + '\n');
const request = (method, params) => new Promise(resolve => { const i = nextId++; pending.set(i, resolve); send({ jsonrpc: '2.0', id: i, method, params }); });
child.stderr.on('data', d => process.stderr.write('[host stderr] ' + d));
child.stdout.on('data', chunk => {
  buffer += chunk;
  let i;
  while ((i = buffer.indexOf('\n')) >= 0) {
    const m = JSON.parse(buffer.slice(0, i)); buffer = buffer.slice(i + 1);
    if (m.method && m.id !== undefined) { console.log('request from host:', m.method, JSON.stringify(m.params).slice(0, 160)); send({ jsonrpc: '2.0', id: m.id, result: null }); }
    else if (m.method) { if (!['output/append'].includes(m.method) || process.env.VERBOSE) console.log('notification:', m.method, JSON.stringify(m.params).slice(0, 240)); }
    else if (pending.has(m.id)) { pending.get(m.id)(m.result); pending.delete(m.id); }
  }
});

(async () => {
  console.log('initialize', JSON.stringify(await request('initialize', { root: workspace, storageRoot: storage, extensions: [{ id, path: path.resolve(extensionDir) }] })));
  const uri = 'file://' + path.resolve(file);
  send({ jsonrpc: '2.0', method: 'document/open', params: { uri, languageId, version: 1, text: fs.readFileSync(file, 'utf8') } });
  await new Promise(r => setTimeout(r, Number(process.env.WAIT_MS || 8000)));
  const state = await request('debug/state', {});
  console.log('state', JSON.stringify(state, null, 1));
  const line = Number(process.env.LINE || 1), column = Number(process.env.COLUMN || 1);
  for (const kind of ['completion', 'hover', 'definition', 'documentSymbol']) {
    const p = state.providers.find(x => x.kind === kind);
    if (!p) continue;
    const answer = await request('provider/invoke', { handle: p.handle, method: kind === 'completion' ? 'complete' : kind, uri, position: { lineNumber: line, column }, context: { triggerKind: 0 } });
    console.log(kind, JSON.stringify(answer).slice(0, 400));
  }
  await request('shutdown', {});
})();
