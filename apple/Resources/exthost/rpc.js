'use strict';
// JSON-RPC 2.0 over newline-delimited JSON on stdin/stdout. One message per line, UTF-8.
// stdout belongs to the protocol: nothing else may write to it (host.js redirects console and process.stdout.write).

class Rpc {
  constructor(input, writeLine) {
    this.writeLine = writeLine;
    this.nextId = 1;
    this.pending = new Map();
    this.requestHandlers = new Map();
    this.notificationHandlers = new Map();
    this.buffer = '';
    input.setEncoding('utf8');
    input.on('data', chunk => this.feed(chunk));
    input.on('end', () => { if (this.onClose) this.onClose(); });
  }

  feed(chunk) {
    this.buffer += chunk;
    let index;
    while ((index = this.buffer.indexOf('\n')) >= 0) {
      const line = this.buffer.slice(0, index).trim();
      this.buffer = this.buffer.slice(index + 1);
      if (line) this.dispatch(line);
    }
  }

  dispatch(line) {
    let message;
    try { message = JSON.parse(line); } catch (e) { return; }
    if (message.method !== undefined) {
      if (message.id !== undefined && message.id !== null) this.handleRequest(message);
      else this.handleNotification(message);
    } else if (message.id !== undefined) {
      const entry = this.pending.get(message.id);
      if (!entry) return;
      this.pending.delete(message.id);
      if (message.error) {
        const error = new Error(message.error.message || 'RPC error');
        error.code = message.error.code;
        entry.reject(error);
      } else entry.resolve(message.result === undefined ? null : message.result);
    }
  }

  async handleRequest(message) {
    const handler = this.requestHandlers.get(message.method);
    if (!handler) return this.write({ jsonrpc: '2.0', id: message.id, error: { code: -32601, message: 'Method not found: ' + message.method } });
    try {
      const result = await handler(message.params || {});
      this.write({ jsonrpc: '2.0', id: message.id, result: result === undefined ? null : result });
    } catch (e) {
      this.write({ jsonrpc: '2.0', id: message.id, error: { code: -32000, message: String((e && e.message) || e) } });
    }
  }

  handleNotification(message) {
    const handler = this.notificationHandlers.get(message.method);
    if (handler) { try { handler(message.params || {}); } catch (e) { /* a notification has no reply channel */ } }
  }

  write(message) { this.writeLine(JSON.stringify(message) + '\n'); }
  onRequest(method, handler) { this.requestHandlers.set(method, handler); }
  onNotification(method, handler) { this.notificationHandlers.set(method, handler); }
  notify(method, params) { this.write({ jsonrpc: '2.0', method, params: params === undefined ? {} : params }); }
  request(method, params) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.write({ jsonrpc: '2.0', id, method, params: params === undefined ? {} : params });
    });
  }
}

module.exports = { Rpc };
