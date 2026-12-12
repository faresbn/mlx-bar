#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# fetch-engine-assets.sh: get, build and checksum what mlx-bar.app carries to
# install its engines (plan §3, M1). Run once per engine version; build.sh
# then copies the result into Contents/Resources/engines/.
#
#   uv 0.13.0                              the installer, Developer ID signed
#   omlx-0.7.3/omlx-0.7.3-…whl             oMLX's release wheel
#   omlx-0.7.3/{mlx_lm,mlx_vlm,mlx_audio,mlx_embeddings}-…whl
#                                          oMLX's four git-only dependencies,
#                                          built here once from their pinned
#                                          commits, so a user's Mac needs no git
#
# Everything lands in Resources/engines/assets.nosync/ (gitignored; *.nosync
# keeps iCloud out). Every file is checked against Resources/engines/
# assets.sha256, which is committed. A mismatch stops the script, and
# build.sh repeats the check, so a swapped file fails the build (plan §11,
# R5).
#
# Why the git dependencies are built here rather than fetched as GitHub
# archives at install time: research found mlx-audio's archive can't be
# unpacked by uv (a file name with a colon; revlog consultation 4).
#
# Reproducibility: the builds run with SOURCE_DATE_EPOCH set to each commit's
# time and with build tools resolved as of LOCK_DATE, so a rebuild normally
# gives the same bytes. If one doesn't, the manifest check fails and says so;
# re-run with --record and then Scripts/lock-engines.sh.
#
# Nothing is written outside the repo: clones, uv's cache and the build
# Python all live under assets.nosync/.work/. git's own config is not read.
#
# Usage:
#   Scripts/fetch-engine-assets.sh            fetch or build what's missing, verify all
#   Scripts/fetch-engine-assets.sh --verify   only verify (build.sh uses this)
#   Scripts/fetch-engine-assets.sh --record   write the manifest from what's built
#                                             (only when changing a pin)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENGINES="$ROOT/Resources/engines"
ASSETS="$ENGINES/assets.nosync"
WORK="$ASSETS/.work"
MANIFEST="$ENGINES/assets.sha256"

MODE="fetch"
case "${1:-}" in
  "")        ;;
  --verify)  MODE="verify" ;;
  --record)  MODE="record" ;;
  *) echo "unknown argument: $1" >&2; exit 2 ;;
esac

# --- Pins. Change these only together with Scripts/lock-engines.sh. ---------

UV_VERSION="0.13.0"
UV_TARBALL_URL="https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-aarch64-apple-darwin.tar.gz"
UV_TARBALL_SHA256="a9c1b29002cf3c83f07fa9cd8a887a3be0107d90e23189721221e7257db8e3d6"
UV_TEAM_ID="2DC432GLL2"   # Astral's Developer ID team
# The copy research verified (research §5). Read only; used when present so a
# rebuild doesn't need the network for uv.
UV_RESEARCH_COPY="$HOME/Library/Application Support/mlx-bar-research/bin/uv"

OMLX_VERSION="0.7.3"
OMLX_WHEEL="omlx-$OMLX_VERSION-cp313-cp313-macosx_15_0_universal2.whl"
OMLX_WHEEL_URL="https://github.com/jundot/omlx/releases/download/v$OMLX_VERSION/$OMLX_WHEEL"
OMLX_WHEEL_SHA256="9b09aa8f5f446ec2feba6c11f3ba16892580f4ac083b0e640867136d7e38a67d"
OMLX_RESEARCH_COPY="$HOME/Library/Application Support/mlx-bar-research/wheels-$OMLX_VERSION/$OMLX_WHEEL"

# oMLX 0.7.3's git-only dependencies (its pyproject.toml at the v0.7.3 tag).
# name|repository|commit
GIT_DEPS=(
  "mlx-lm|https://github.com/ml-explore/mlx-lm|0d4d3d04f8ab7ce4a51e7209e8615755a48ba94d"
  "mlx-vlm|https://github.com/Blaizzy/mlx-vlm|138d7617d39653b39a5cbc379b1b5907a4481d67"
  "mlx-audio|https://github.com/Blaizzy/mlx-audio|8c244a1faff44cfa69e3151c195f52a4c1c90be5"
  "mlx-embeddings|https://github.com/Blaizzy/mlx-embeddings|32981fa4e8064ed664b52071789dd18271fe4206"
)

# Build tools are resolved as of this moment (shared with lock-engines.sh).
LOCK_DATE="2026-11-15T12:00:00Z"
PYTHON_VERSION="3.13.16"

# ---------------------------------------------------------------------------

OMLX_DIR="$ASSETS/omlx-$OMLX_VERSION"
mkdir -p "$ASSETS" "$OMLX_DIR"

sha() { shasum -a 256 "$1" | awk '{print $1}'; }

# The expected hash for a path relative to $ASSETS, from the manifest.
expected() {
  [[ -f "$MANIFEST" ]] || return 0
  awk -v p="$1" '$2 == p { print $1 }' "$MANIFEST"
}

check_uv_signature() {
  local team
  team="$(codesign -dv "$1" 2>&1 | awk -F= '/^TeamIdentifier=/ {print $2}')"
  if [[ "$team" != "$UV_TEAM_ID" ]]; then
    echo "uv at $1 is not signed by Astral (team '$team', expected $UV_TEAM_ID)" >&2
    exit 1
  fi
  codesign --verify --strict "$1"
}

# --- uv ---------------------------------------------------------------------

fetch_uv() {
  local dest="$ASSETS/uv"
  if [[ -x "$dest" ]] && [[ "$(sha "$dest")" == "$(expected uv)" ]]; then return; fi
  if [[ -x "$UV_RESEARCH_COPY" ]]; then
    echo "==> uv $UV_VERSION from the research copy"
    cp "$UV_RESEARCH_COPY" "$dest.partial"
  else
    echo "==> downloading uv $UV_VERSION"
    local tmp="$WORK/uv-download"
    rm -rf "$tmp"; mkdir -p "$tmp"
    timeout 300 curl -fsSL --proto '=https' "$UV_TARBALL_URL" -o "$tmp/uv.tar.gz"
    if [[ "$(sha "$tmp/uv.tar.gz")" != "$UV_TARBALL_SHA256" ]]; then
      echo "uv tarball checksum mismatch" >&2; exit 1
    fi
    tar -xzf "$tmp/uv.tar.gz" -C "$tmp"
    cp "$tmp/uv-aarch64-apple-darwin/uv" "$dest.partial"
  fi
  chmod 755 "$dest.partial"
  check_uv_signature "$dest.partial"
  [[ "$("$dest.partial" --version | awk '{print $2}')" == "$UV_VERSION" ]] || { echo "not uv $UV_VERSION" >&2; exit 1; }
  mv "$dest.partial" "$dest"
}

# --- oMLX's release wheel ----------------------------------------------------

fetch_omlx_wheel() {
  local dest="$OMLX_DIR/$OMLX_WHEEL"
  if [[ -f "$dest" ]] && [[ "$(sha "$dest")" == "$OMLX_WHEEL_SHA256" ]]; then return; fi
  if [[ -f "$OMLX_RESEARCH_COPY" ]]; then
    echo "==> oMLX $OMLX_VERSION wheel from the research copy"
    cp "$OMLX_RESEARCH_COPY" "$dest.partial"
  else
    echo "==> downloading the oMLX $OMLX_VERSION wheel"
    timeout 600 curl -fsSL --proto '=https' "$OMLX_WHEEL_URL" -o "$dest.partial"
  fi
  if [[ "$(sha "$dest.partial")" != "$OMLX_WHEEL_SHA256" ]]; then
    rm -f "$dest.partial"
    echo "oMLX wheel checksum mismatch" >&2; exit 1
  fi
  mv "$dest.partial" "$dest"
}

# --- The four git-only dependencies -------------------------------------------

# uv for the builds, confined to .work (the same variables mlx-bar sets).
build_env() {
  env -i \
    HOME="$HOME" \
    PATH="/opt/homebrew/bin:/usr/bin:/bin" \
    LANG="en_US.UTF-8" \
    UV_CACHE_DIR="$WORK/uv-cache" \
    UV_PYTHON_INSTALL_DIR="$WORK/python" \
    UV_PYTHON_CACHE_DIR="$WORK/python-downloads" \
    UV_PYTHON_INSTALL_BIN=0 \
    UV_TOOL_DIR="$WORK/uv-tools" \
    UV_TOOL_BIN_DIR="$WORK/uv-tools/bin" \
    UV_CREDENTIALS_DIR="$WORK/uv-credentials" \
    UV_NO_CONFIG=1 UV_NO_SYSTEM_CONFIG=1 UV_MANAGED_PYTHON=1 UV_NO_MODIFY_PATH=1 \
    UV_PYTHON_DOWNLOADS=automatic \
    UV_EXCLUDE_NEWER="$LOCK_DATE" \
    XDG_CACHE_HOME="$WORK/xdg/cache" XDG_DATA_HOME="$WORK/xdg/data" \
    XDG_CONFIG_HOME="$WORK/xdg/config" XDG_BIN_HOME="$WORK/xdg/bin" \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
    TMPDIR="$WORK/tmp" \
    "$@"
}

# The wheel already built for a dependency, if any (one per name).
built_wheel() {
  local stem="${1//-/_}"
  find "$OMLX_DIR" -maxdepth 1 -name "${stem}-*.whl" | head -1
}

build_git_dep() {
  local name="$1" repo="$2" commit="$3"
  local existing; existing="$(built_wheel "$name")"
  if [[ -n "$existing" ]]; then
    local rel="omlx-$OMLX_VERSION/$(basename "$existing")"
    if [[ "$MODE" == "record" || "$(sha "$existing")" == "$(expected "$rel")" ]]; then return; fi
    echo "==> $rel doesn't match the manifest; rebuilding" >&2
    rm -f "$existing"
  fi

  echo "==> building $name at ${commit:0:10}"
  local src="$WORK/src/$name"
  if [[ ! -d "$src/.git" ]]; then
    rm -rf "$src"
    # Blobless, with tags, so setuptools-scm can name mlx-lm's version the
    # way a normal checkout does (0.32.3.dev8+g0d4d3d04f).
    build_env timeout 900 git clone --quiet --filter=blob:none --no-checkout "$repo" "$src"
  fi
  build_env git -C "$src" -c advice.detachedHead=false checkout --quiet --force "$commit"
  build_env git -C "$src" clean -fdxq
  local epoch; epoch="$(git -C "$src" log -1 --format=%ct)"
  mkdir -p "$WORK/tmp" "$WORK/out-$name"
  rm -rf "$WORK/out-$name"/*
  build_env SOURCE_DATE_EPOCH="$epoch" timeout 900 \
    "$ASSETS/uv" build --wheel --python "$PYTHON_VERSION" --no-config \
    --out-dir "$WORK/out-$name" "$src"
  local whl; whl="$(find "$WORK/out-$name" -maxdepth 1 -name '*.whl' | head -1)"
  [[ -n "$whl" ]] || { echo "no wheel built for $name" >&2; exit 1; }
  mv "$whl" "$OMLX_DIR/"
}

# --- Manifest ---------------------------------------------------------------

asset_list() {
  ( cd "$ASSETS" && { echo uv; find "omlx-$OMLX_VERSION" -maxdepth 1 -name '*.whl' | sort; } )
}

record_manifest() {
  {
    echo "# SPDX-License-Identifier: Apache-2.0"
    echo "# Checksums of what mlx-bar.app carries in Contents/Resources/engines/."
    echo "# Written by Scripts/fetch-engine-assets.sh --record; checked by it and by"
    echo "# Scripts/build.sh. The files themselves are in assets.nosync/ (gitignored)."
    ( cd "$ASSETS" && asset_list | while read -r f; do shasum -a 256 "$f"; done )
  } > "$MANIFEST"
  echo "==> wrote $MANIFEST"
}

verify_manifest() {
  [[ -f "$MANIFEST" ]] || { echo "no manifest at $MANIFEST; run with --record" >&2; exit 1; }
  ( cd "$ASSETS" && grep -v '^#' "$MANIFEST" | shasum -a 256 -c --quiet - ) || {
    echo "engine assets don't match $MANIFEST" >&2; exit 1; }
  # Nothing unlisted either: every carried file is in the manifest.
  local listed; listed="$(grep -v '^#' "$MANIFEST" | awk '{print $2}' | sort)"
  local present; present="$(asset_list | sort)"
  if [[ "$listed" != "$present" ]]; then
    echo "assets.nosync holds files the manifest doesn't list (or misses some):" >&2
    diff <(echo "$listed") <(echo "$present") >&2 || true
    exit 1
  fi
  check_uv_signature "$ASSETS/uv"
  echo "==> engine assets verified"
}

if [[ "$MODE" == "verify" ]]; then
  verify_manifest
  exit 0
fi

mkdir -p "$WORK"
fetch_uv
fetch_omlx_wheel
for dep in "${GIT_DEPS[@]}"; do
  IFS='|' read -r name repo commit <<< "$dep"
  build_git_dep "$name" "$repo" "$commit"
done

if [[ "$MODE" == "record" ]]; then
  record_manifest
fi
verify_manifest
