#!/usr/bin/env bash
# Downloads the pinned Node.js runtime that runs VS Code extensions (the extension host, see docs/EXTENSION-HOST.md)
# into Resources/node. Direct-download builds only: the Mac App Store sandbox cannot start it.
#
# The release is pinned by version and by SHA-256 of the official tarball (nodejs.org/dist/vVERSION/SHASUMS256.txt),
# so a changed download fails the build. To upgrade: change VERSION and both digests together, then rerun.
# Only bin/node and the licence are kept (npm, headers and docs are not needed).
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="22.23.5"
SHA_ARM64="e7131995759b61a0170b646010d2ad35a5d37b4cb0d471f3e8317eac6f742f3d"
SHA_X64="c53383238206b9ae4db23c5d8a63645e2e753bec8ab51a49cc81939aa64e9422"
DEST="Resources/node"

case "${GITWOLF_NODE_ARCH:-$(uname -m)}" in
  arm64) PLATFORM="darwin-arm64"; SHA="$SHA_ARM64" ;;
  x86_64|x64) PLATFORM="darwin-x64"; SHA="$SHA_X64" ;;
  *) echo "Unsupported architecture: ${GITWOLF_NODE_ARCH:-$(uname -m)}" >&2; exit 1 ;;
esac

STAMP="$VERSION-$PLATFORM"
if [ -x "$DEST/bin/node" ] && [ "$(cat "$DEST/VERSION" 2>/dev/null || true)" = "$STAMP" ]; then exit 0; fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
NAME="node-v$VERSION-$PLATFORM"
curl -fsSL --proto '=https' --tlsv1.2 -o "$WORK/$NAME.tar.gz" "https://nodejs.org/dist/v$VERSION/$NAME.tar.gz"
ACTUAL="$(shasum -a 256 "$WORK/$NAME.tar.gz" | cut -d' ' -f1)"
[ "$ACTUAL" = "$SHA" ] || { echo "Node.js checksum mismatch for $NAME (got $ACTUAL)" >&2; exit 1; }
tar -xzf "$WORK/$NAME.tar.gz" -C "$WORK" "$NAME/bin/node" "$NAME/LICENSE"
rm -rf "$DEST"
mkdir -p "$DEST/bin"
cp "$WORK/$NAME/bin/node" "$DEST/bin/node"
cp "$WORK/$NAME/LICENSE" "$DEST/LICENSE"
echo "$STAMP" > "$DEST/VERSION"
echo "Node.js $VERSION ($PLATFORM) installed in $DEST"
