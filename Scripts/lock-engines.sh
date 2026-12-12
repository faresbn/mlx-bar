#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# lock-engines.sh: write the hash-locked package lists mlx-bar installs its
# engines from (plan §3, M1; §11, R5):
#
#   Resources/engines/optiq-0.8.2.lock.txt
#   Resources/engines/omlx-0.7.3.lock.txt
#
# Each names every package with its exact version and sha256 hashes, for
# Python 3.13 on Apple-silicon macOS 27. mlx-bar installs with
# `uv pip sync --require-hashes --no-build`, so nothing outside the lock, and
# nothing unhashed, can be installed.
#
# oMLX's release wheel and its four git-only dependencies are files the app
# carries (Scripts/fetch-engine-assets.sh). The lock names them as
# `file://{MLXBAR_ENGINE_ASSETS}/…`; mlx-bar replaces the token with the
# app's own Resources/engines folder at install time.
#
# The `# mlx-bar-…:` header lines are read by mlx-bar (EngineLock.swift):
# engine, version, Python, the entry point, a disk estimate for the free-space
# check (R18) and the modules imported to check the install loads. They live
# here, beside the packages they describe, so each number has one home (R30).
#
# Resolution is pinned to LOCK_DATE, so re-running gives the same lock unless
# a pin below changes. Run Scripts/fetch-engine-assets.sh first.
#
# Nothing is written outside the repo: uv's cache and Python live under
# Resources/engines/assets.nosync/.work/.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENGINES="$ROOT/Resources/engines"
ASSETS="$ENGINES/assets.nosync"
WORK="$ASSETS/.work/lock"
UV="$ASSETS/uv"

# --- Pins (shared with fetch-engine-assets.sh) ------------------------------
OPTIQ_VERSION="0.8.2"
OMLX_VERSION="0.7.3"
OMLX_WHEEL="omlx-$OMLX_VERSION-cp313-cp313-macosx_15_0_universal2.whl"
PYTHON_VERSION="3.13.16"
LOCK_DATE="2026-11-15T12:00:00Z"
# Measured in research §5 (environment 488 MB and 1.2 GB), doubled for the
# download cache that exists while installing.
OPTIQ_DISK_ESTIMATE=1100000000
OMLX_DISK_ESTIMATE=2600000000
OPTIQ_IMPORTS="mlx.core mlx_lm optiq tokenizers"
OMLX_IMPORTS="mlx.core mlx_lm mlx_vlm mlx_embeddings omlx tokenizers"
# ---------------------------------------------------------------------------

[[ -x "$UV" ]] || { echo "no uv at $UV; run Scripts/fetch-engine-assets.sh" >&2; exit 1; }
"$ROOT/Scripts/fetch-engine-assets.sh" --verify

OMLX_DIR="$ASSETS/omlx-$OMLX_VERSION"
mkdir -p "$WORK/tmp"

uv_env() {
  env -i \
    HOME="$HOME" PATH="/usr/bin:/bin" LANG="en_US.UTF-8" \
    UV_CACHE_DIR="$WORK/uv-cache" \
    UV_PYTHON_INSTALL_DIR="$WORK/python" \
    UV_PYTHON_CACHE_DIR="$WORK/python-downloads" \
    UV_PYTHON_INSTALL_BIN=0 \
    UV_TOOL_DIR="$WORK/uv-tools" UV_TOOL_BIN_DIR="$WORK/uv-tools/bin" \
    UV_CREDENTIALS_DIR="$WORK/uv-credentials" \
    UV_NO_CONFIG=1 UV_NO_SYSTEM_CONFIG=1 UV_MANAGED_PYTHON=1 UV_NO_MODIFY_PATH=1 \
    UV_PYTHON_DOWNLOADS=automatic \
    XDG_CACHE_HOME="$WORK/xdg/cache" XDG_DATA_HOME="$WORK/xdg/data" \
    XDG_CONFIG_HOME="$WORK/xdg/config" XDG_BIN_HOME="$WORK/xdg/bin" \
    TMPDIR="$WORK/tmp" \
    MACOSX_DEPLOYMENT_TARGET=27.0 \
    "$@"
}

compile() {
  # $1 = output, then extra args. Run from $WORK so uv's annotations name the
  # input files relatively, not by this Mac's paths.
  local out="$1"; shift
  ( cd "$WORK" && uv_env timeout 600 "$UV" pip compile \
      --python "$PYTHON_VERSION" \
      --python-version 3.13 --python-platform aarch64-apple-darwin \
      --generate-hashes --exclude-newer "$LOCK_DATE" \
      --no-header --annotation-style line --quiet \
      "$@" -o "$out.body" )
}

header() {
  # engine version python executable estimate imports
  cat <<EOF
# SPDX-License-Identifier: Apache-2.0
# mlx-bar engine lock (plan §3, M1). Written by Scripts/lock-engines.sh;
# don't edit by hand. Installed with uv pip sync --require-hashes --no-build.
# mlx-bar-engine: $1
# mlx-bar-version: $2
# mlx-bar-python: $3
# mlx-bar-executable: $4
# mlx-bar-disk-estimate-bytes: $5
# mlx-bar-verify-imports: $6
# mlx-bar-resolved-as-of: $LOCK_DATE
EOF
}

# --- optiq ------------------------------------------------------------------
echo "==> locking optiq $OPTIQ_VERSION"
echo "mlx-optiq==$OPTIQ_VERSION" > "$WORK/optiq-req.txt"
compile "$WORK/optiq.lock" optiq-req.txt
OPTIQ_OUT="$ENGINES/optiq-$OPTIQ_VERSION.lock.txt"
{ header optiq "$OPTIQ_VERSION" "$PYTHON_VERSION" optiq "$OPTIQ_DISK_ESTIMATE" "$OPTIQ_IMPORTS"
  cat "$WORK/optiq.lock.body"; } > "$OPTIQ_OUT"

# --- oMLX -------------------------------------------------------------------
echo "==> locking oMLX $OMLX_VERSION"
wheel_for() {
  local f; f="$(find "$OMLX_DIR" -maxdepth 1 -name "${1//-/_}-*.whl" | head -1)"
  [[ -n "$f" ]] || { echo "no wheel for $1 in $OMLX_DIR" >&2; exit 1; }
  echo "$f"
}
echo "omlx @ file://$OMLX_DIR/$OMLX_WHEEL" > "$WORK/omlx-req.txt"
# oMLX's own [tool.uv] override-dependencies (mlx, mlx-lm), plus its other
# git dependencies pointed at the wheels built from the same commits.
{
  echo "mlx==0.32.4"
  for dep in mlx-lm mlx-vlm mlx-audio mlx-embeddings; do
    echo "$dep @ file://$(wheel_for "$dep")"
  done
} > "$WORK/omlx-overrides.txt"
compile "$WORK/omlx.lock" --override omlx-overrides.txt omlx-req.txt
OMLX_OUT="$ENGINES/omlx-$OMLX_VERSION.lock.txt"
{ header omlx "$OMLX_VERSION" "$PYTHON_VERSION" omlx "$OMLX_DISK_ESTIMATE" "$OMLX_IMPORTS"
  sed "s#file://$ASSETS#file://{MLXBAR_ENGINE_ASSETS}#g" "$WORK/omlx.lock.body"; } > "$OMLX_OUT"

# --- Checks -----------------------------------------------------------------
for f in "$OPTIQ_OUT" "$OMLX_OUT"; do
  if grep -q "$HOME" "$f"; then
    echo "$f mentions this Mac's home folder" >&2; exit 1
  fi
  if grep -E '^[a-z0-9]' "$f" | grep -v -- '--hash=' | grep -q -v '\\$'; then
    echo "$f has an entry without a hash" >&2; exit 1
  fi
  echo "==> wrote $f ($(grep -c -E '^[a-zA-Z0-9]' "$f") packages)"
done
grep -q "^mlx-optiq==$OPTIQ_VERSION " "$OPTIQ_OUT"
for dep in omlx mlx-lm mlx-vlm mlx-audio mlx-embeddings; do
  grep -q "^$dep @ file://{MLXBAR_ENGINE_ASSETS}/omlx-$OMLX_VERSION/" "$OMLX_OUT" \
    || { echo "$dep is not taken from the carried assets" >&2; exit 1; }
done
