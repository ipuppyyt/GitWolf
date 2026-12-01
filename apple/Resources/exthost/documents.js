'use strict';
const { Position, Range } = require('./types');

class TextDocument {
  constructor(uri, languageId, version, text) {
    this.uri = uri; this.languageId = languageId; this.version = version;
    this._text = text; this._starts = null;
    this.isDirty = false; this.isClosed = false; this.isUntitled = false;
    this.encoding = 'utf8';
  }
  get fileName() { return this.uri.fsPath; }
  get eol() { return this._text.includes('\r\n') ? 2 : 1; }
  get lineCount() { return this._lines().length; }
  _lines() {
    if (!this._starts) {
      const s = [0];
      for (let i = 0; i < this._text.length; i++) if (this._text.charCodeAt(i) === 10) s.push(i + 1);
      this._starts = s;
    }
    return this._starts;
  }
  setText(text) { this._text = text; this._starts = null; }
  replace(start, length, text) { this._text = this._text.slice(0, start) + text + this._text.slice(start + length); this._starts = null; }
  getText(range) { return range ? this._text.slice(this.offsetAt(range.start), this.offsetAt(range.end)) : this._text; }
  offsetAt(position) {
    const starts = this._lines();
    if (position.line >= starts.length) return this._text.length;
    if (position.line < 0) return 0;
    const lineEnd = position.line + 1 < starts.length ? starts[position.line + 1] - 1 : this._text.length;
    return Math.min(starts[position.line] + Math.max(0, position.character), lineEnd);
  }
  positionAt(offset) {
    const starts = this._lines();
    offset = Math.max(0, Math.min(offset, this._text.length));
    let low = 0, high = starts.length - 1;
    while (low < high) { const mid = (low + high + 1) >> 1; if (starts[mid] <= offset) low = mid; else high = mid - 1; }
    return new Position(low, offset - starts[low]);
  }
  lineAt(arg) {
    const line = typeof arg === 'number' ? arg : arg.line;
    const starts = this._lines();
    if (line < 0 || line >= starts.length) throw new Error('Illegal value for `line`');
    const end = line + 1 < starts.length ? starts[line + 1] : this._text.length;
    const full = this._text.slice(starts[line], end);
    const text = full.replace(/\r?\n$/, '');
    return { lineNumber: line, text, range: new Range(line, 0, line, text.length), rangeIncludingLineBreak: new Range(line, 0, line, full.length),
      firstNonWhitespaceCharacterIndex: /^\s*/.exec(text)[0].length, isEmptyOrWhitespace: !text.trim() };
  }
  validatePosition(p) {
    const lines = this.lineCount;
    if (p.line < 0) return new Position(0, 0);
    if (p.line >= lines) return this.lineAt(lines - 1).range.end;
    return new Position(p.line, Math.max(0, Math.min(p.character, this.lineAt(p.line).text.length)));
  }
  validateRange(r) { return new Range(this.validatePosition(r.start), this.validatePosition(r.end)); }
  getWordRangeAtPosition(position, regex) {
    const re = regex ? new RegExp(regex.source, regex.flags.includes('g') ? regex.flags : regex.flags + 'g') : /(-?\d*\.\d\w*)|([^`~!@#%^&*()\-=+[{\]}\\|;:'",.<>/?\s]+)/g;
    const line = this.lineAt(position.line).text;
    let m;
    while ((m = re.exec(line))) {
      if (m[0].length === 0) { re.lastIndex++; continue; }
      if (m.index <= position.character && position.character <= m.index + m[0].length) return new Range(position.line, m.index, position.line, m.index + m[0].length);
      if (m.index > position.character) break;
    }
    return undefined;
  }
  save() { return Promise.resolve(false); }
}

module.exports = { TextDocument };
