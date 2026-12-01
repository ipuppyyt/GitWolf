'use strict';
// Glob patterns as VS Code uses them in document selectors and activation events: ** * ? {a,b} [abc].

function toRegExp(pattern) {
  let out = '', i = 0, braces = 0;
  while (i < pattern.length) {
    const c = pattern[i];
    if (c === '*') {
      if (pattern[i + 1] === '*') {
        i += 2;
        if (pattern[i] === '/') { out += '(?:.*/)?'; i++; } else out += '.*';
        continue;
      }
      out += '[^/]*';
    } else if (c === '?') out += '[^/]';
    else if (c === '{') { out += '(?:'; braces++; }
    else if (c === '}' && braces) { out += ')'; braces--; }
    else if (c === ',' && braces) out += '|';
    else if (c === '[') { const end = pattern.indexOf(']', i); if (end > i) { out += pattern.slice(i, end + 1).replace('[!', '[^'); i = end; } else out += '\\['; }
    else out += c.replace(/[.+^$()|\\\]]/g, '\\$&');
    i++;
  }
  return new RegExp('^' + out + '$');
}

const cache = new Map();
function matches(pattern, path) {
  let re = cache.get(pattern);
  if (!re) { re = toRegExp(pattern); cache.set(pattern, re); }
  return re.test(path);
}

// Match a file path (absolute) the way VS Code does: patterns without a slash match the base name,
// others match the whole path or the path relative to the workspace root.
function matchesPath(pattern, absolute, root) {
  if (!pattern.includes('/')) return matches(pattern, absolute.split('/').pop());
  if (matches(pattern, absolute)) return true;
  if (root && absolute.startsWith(root + '/')) return matches(pattern, absolute.slice(root.length + 1));
  return matches(pattern.startsWith('**/') ? pattern : '**/' + pattern, absolute);
}

module.exports = { matches, matchesPath };
