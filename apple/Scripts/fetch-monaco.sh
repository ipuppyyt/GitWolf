#!/usr/bin/env bash
# Downloads the Monaco editor (the editor core of VS Code, MIT licence) into Resources/monaco/vs,
# the TextMate grammar engine (vscode-textmate and vscode-oniguruma, MIT) and the grammars VS Code ships with
# (the tm-grammars package, MIT) into Resources/monaco/tm.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="0.52.2"
INTEGRITY="sha512-GEQWEZmfkOGLdd3XK8ryrfWz3AIP8YymVXiPHEdewrUq7mh0qrKrfHLNCXcbB6sTnMLnOZ3ztSiKcciFUkIJwQ=="
DEST="Resources/monaco/vs"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
TM_DEST="Resources/monaco/tm"
if [ ! -f "$TM_DEST/onig.wasm" ]; then
  TM_VERSION="9.2.0"; TM_INTEGRITY="sha512-rkvG4SraZQaPSN/5XjwKswdU0OP9MF28QjrYzUBbhb8QyG3ljB1Ky996m++jiI7KdiAP2CkBiQZd9pqEDTClqA=="
  ON_VERSION="2.0.1"; ON_INTEGRITY="sha512-poJU8iHIWnC3vgphJnrLZyI3YdqRlR27xzqDmpPXYzA93R4Gk8z7T6oqDzDoHjoikA2aS82crdXFkjELCdJsjQ=="
  (cd "$WORK" && npm pack "vscode-textmate@$TM_VERSION" "vscode-oniguruma@$ON_VERSION" --silent --ignore-scripts >/dev/null)
  for pair in "vscode-textmate-$TM_VERSION:$TM_INTEGRITY" "vscode-oniguruma-$ON_VERSION:$ON_INTEGRITY"; do
    FILE="$WORK/${pair%%:*}.tgz"
    [ "sha512-$(openssl dgst -sha512 -binary "$FILE" | openssl base64 -A)" = "${pair#*:}" ] || { echo "${pair%%:*} checksum mismatch" >&2; exit 1; }
  done
  mkdir -p "$WORK/tm" "$WORK/on" "$TM_DEST"
  tar -xzf "$WORK/vscode-textmate-$TM_VERSION.tgz" -C "$WORK/tm"
  tar -xzf "$WORK/vscode-oniguruma-$ON_VERSION.tgz" -C "$WORK/on"
  cp "$WORK/tm/package/release/main.js" "$TM_DEST/textmate.js"
  cp "$WORK/on/package/release/main.js" "$TM_DEST/oniguruma.js"
  cp "$WORK/on/package/release/onig.wasm" "$TM_DEST/onig.wasm"
  cp "$WORK/tm/package/LICENSE.md" Resources/monaco/LICENSE-vscode-textmate.txt
  cp "$WORK/on/package/LICENSE.txt" Resources/monaco/LICENSE-vscode-oniguruma.txt
  echo "TextMate engine installed in $TM_DEST"
fi
GRAMMARS_DEST="Resources/monaco/tm/grammars"
if [ ! -f "$GRAMMARS_DEST/index.json" ]; then
  GR_VERSION="1.32.22"; GR_INTEGRITY="sha512-VKWL+UiqlGqbGHonRbrBc0kkqDIHUUiVO/A2rBTBz5LBXKA8Fe2f34O1YiBI7ED37tTUlT3MGmLf9+0F/H4/Ww=="
  (cd "$WORK" && npm pack "tm-grammars@$GR_VERSION" --silent --ignore-scripts >/dev/null)
  FILE="$WORK/tm-grammars-$GR_VERSION.tgz"
  [ "sha512-$(openssl dgst -sha512 -binary "$FILE" | openssl base64 -A)" = "$GR_INTEGRITY" ] || { echo "tm-grammars checksum mismatch" >&2; exit 1; }
  mkdir -p "$WORK/gr" "$GRAMMARS_DEST"
  tar -xzf "$FILE" -C "$WORK/gr"
  cp "$WORK"/gr/package/grammars/*.json "$GRAMMARS_DEST/"
  cp "$WORK/gr/package/LICENSE" Resources/monaco/LICENSE-tm-grammars.txt
  (cd "$GRAMMARS_DEST" && node -e 'const fs=require("fs");const o={};for(const f of fs.readdirSync(".")){if(f==="index.json"||!f.endsWith(".json"))continue;try{o[JSON.parse(fs.readFileSync(f)).scopeName]=f}catch(e){}}fs.writeFileSync("index.json",JSON.stringify(o))')
  echo "Built-in grammars installed in $GRAMMARS_DEST"
fi
[ -f "$DEST/loader.js" ] && exit 0
(cd "$WORK" && npm pack "monaco-editor@$VERSION" --silent --ignore-scripts >/dev/null)
ARCHIVE="$WORK/monaco-editor-$VERSION.tgz"
ACTUAL="sha512-$(openssl dgst -sha512 -binary "$ARCHIVE" | openssl base64 -A)"
[ "$ACTUAL" = "$INTEGRITY" ] || { echo "Monaco checksum mismatch" >&2; exit 1; }
tar -xzf "$ARCHIVE" -C "$WORK"
rm -rf "$DEST"
mkdir -p "$DEST"
cp "$WORK/package/min/vs/loader.js" "$DEST/"
for dir in base basic-languages editor language; do cp -R "$WORK/package/min/vs/$dir" "$DEST/$dir"; done
cp "$WORK/package/LICENSE" Resources/monaco/LICENSE.txt
echo "Monaco $VERSION installed in $DEST"
