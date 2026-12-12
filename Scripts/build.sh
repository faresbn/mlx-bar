#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# build.sh: produce a runnable mlx-bar.app.
#
# A SwiftPM build plus a hand-assembled bundle, which keeps the repo free of
# an .xcodeproj.
#
# Build output stays out of iCloud's reach (plan §11, R31): the repo lives in
# iCloud-synced ~/Documents, and iCloud skips anything named *.nosync. So
# Swift works in .build.nosync and the app lands in build.nosync/mlx-bar.app.
#
# Usage:
#   Scripts/build.sh              # release build → build.nosync/mlx-bar.app
#   Scripts/build.sh debug        # debug build
#   Scripts/build.sh --run        # build, then relaunch the app
#
# The bundle is ad-hoc signed: enough to run locally, not to distribute.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONFIG="release"
RUN=0
for arg in "$@"; do
  case "$arg" in
    debug)   CONFIG="debug" ;;
    release) CONFIG="release" ;;
    --run)   RUN=1 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

# MLXBAR_SCRATCH and MLXBAR_BUILD_DIR let parallel work use separate folders.
SCRATCH="${MLXBAR_SCRATCH:-$ROOT/.build.nosync}"
APP="${MLXBAR_BUILD_DIR:-$ROOT/build.nosync}/mlx-bar.app"
# Assembled and signed under a name without .app, then renamed. iCloud's
# File Provider tags any *.app folder in ~/Documents with Finder information
# within seconds, even inside *.nosync folders, and codesign refuses to sign
# a bundle carrying it. A signed bundle stays valid after the rename.
STAGE="${APP%.app}.assembling"
CONTENTS="$STAGE/Contents"

# The icon is generated from code (Scripts/make-icon.swift) rather than
# checked in, so build it on demand.
if [[ ! -f "$ROOT/Resources/AppIcon.icns" ]]; then
  echo "==> generating AppIcon.icns"
  swift "$ROOT/Scripts/make-icon.swift"
fi

echo "==> swift build -c $CONFIG"
swift build -c "$CONFIG" --scratch-path "$SCRATCH"

BIN="$(swift build -c "$CONFIG" --scratch-path "$SCRATCH" --show-bin-path)/MLXBar"
if [[ ! -x "$BIN" ]]; then
  echo "build produced no binary at $BIN" >&2
  exit 1
fi

echo "==> assembling $STAGE"
# A stale bundle can keep an old executable or plist around; start clean.
rm -rf "$STAGE"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"

cp "$BIN" "$CONTENTS/MacOS/MLXBar"
cp "$ROOT/Resources/Info.plist" "$CONTENTS/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"

# Apache-2.0 §4(a) and §4(d): the licence and the NOTICE travel with the work.
cp "$ROOT/LICENSE" "$CONTENTS/Resources/LICENSE"
cp "$ROOT/NOTICE"  "$CONTENTS/Resources/NOTICE"

printf 'APPL????' > "$CONTENTS/PkgInfo"

# The engines' lock files and what the app carries to install them (M1):
# uv, oMLX's wheel and its four git-only dependencies. Checked against
# Resources/engines/assets.sha256 first, so a swapped or missing file fails
# the build (plan §11, R5). Scripts/fetch-engine-assets.sh fetches them.
echo "==> engine assets"
"$ROOT/Scripts/fetch-engine-assets.sh" --verify
ENGINES_OUT="$CONTENTS/Resources/engines"
mkdir -p "$ENGINES_OUT"
cp "$ROOT"/Resources/engines/*.lock.txt "$ENGINES_OUT/"
rsync -a --exclude '.work' --exclude '.DS_Store' "$ROOT/Resources/engines/assets.nosync/" "$ENGINES_OUT/"

echo "==> ad-hoc signing"
# Strip extended attributes first: codesign refuses a bundle carrying them
# ("resource fork, Finder information, or similar detritus not allowed").
# Inner code is signed before the outer app: the bundled uv first, then the
# app. Signing the outer app before what's inside it gives an app macOS
# refuses to open.
xattr -cr "$STAGE"
codesign --force --sign - "$ENGINES_OUT/uv"
codesign --force --sign - "$STAGE"
codesign --verify --strict "$STAGE"

rm -rf "$APP"
mv "$STAGE" "$APP"
codesign --verify --strict "$APP"

echo "==> built $APP"

if [[ "$RUN" == "1" ]]; then
  # Quit any previous copy first. A second copy would just bring the first
  # forward and quit (the single-instance lock), so this is what makes
  # --run actually run the new build.
  osascript -e 'quit app id "io.github.faresbn.mlx-bar"' 2>/dev/null || true
  sleep 1
  open "$APP"
  echo "==> launched"
fi
