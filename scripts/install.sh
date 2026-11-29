#!/bin/zsh
# Build, install to /Applications, and link the `yaf` command into ~/.local/bin (or $YAF_BIN_DIR).
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/bundle.sh
DEST=/Applications/YAF.app
# Remove first instead of overwriting in place: a running copy keeps its (unlinked) binary intact.
rm -rf "$DEST"
ditto build/YAF.app "$DEST"
codesign --verify --strict "$DEST"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
BIN_DIR=${YAF_BIN_DIR:-$HOME/.local/bin}
mkdir -p "$BIN_DIR"
ln -sfn "$DEST/Contents/Resources/yaf" "$BIN_DIR/yaf"
echo "installed $DEST and $BIN_DIR/yaf"
[[ ":$PATH:" == *":$BIN_DIR:"* ]] || echo "note: $BIN_DIR is not on PATH" >&2
