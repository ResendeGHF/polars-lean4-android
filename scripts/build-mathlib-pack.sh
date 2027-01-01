#!/usr/bin/env bash
# Build the optional full Mathlib pack for the pinned Lean toolchain.
#
# Requirements:
#   - a host Lean 4.37.1 toolchain (LEAN_HOST_TOOLCHAIN or build/host-lean)
#   - the Android stage1 Lean/Lake build (run build-release.sh first; its lib/lean and lean4/src
#     provide the platform-independent Lean/Lake modules and their .trace files for leantar)
#   - git, python3, curl, zstd/tar, network access for Mathlib's own cache
#
# Output: dist-mathlib/ containing *.pack chunks, manifest.json, meta.json and LICENSE-Mathlib.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LEAN_VERSION="${LEAN_VERSION:-4.37.1}"
MATHLIB_TAG="${MATHLIB_TAG:-v$LEAN_VERSION}"
PACK_ID="${PACK_ID:-mathlib-v$LEAN_VERSION-pack1}"
BASE_URL="${PACK_BASE_URL:-https://github.com/ResendeGHF/polars-lean4-android/releases/download/$PACK_ID/}"
WORK="${MATHLIB_PACK_WORK:-$ROOT/build/mathlib-pack}"
OUT="${MATHLIB_PACK_OUT:-$ROOT/dist-mathlib}"
CORE_LIB_DIR="${CORE_LIB_DIR:-$ROOT/build/stage1/stage/stage1/lib/lean}"
CORE_SRC_DIR="${CORE_SRC_DIR:-$ROOT/build/stage1/lean4/src}"
HOST_TOOLCHAIN="${LEAN_HOST_TOOLCHAIN:-$ROOT/build/host-lean}"
SKIP_RUNTIME_BUILD=0

while [ $# -gt 0 ]; do
  case "$1" in
    --pack-id) PACK_ID="$2"; shift 2 ;;
    --base-url) BASE_URL="$2"; shift 2 ;;
    --mathlib-tag) MATHLIB_TAG="$2"; shift 2 ;;
    --work) WORK="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --core-lib-dir) CORE_LIB_DIR="$2"; shift 2 ;;
    --core-src-dir) CORE_SRC_DIR="$2"; shift 2 ;;
    --host-toolchain) HOST_TOOLCHAIN="$2"; shift 2 ;;
    --skip-runtime-build) SKIP_RUNTIME_BUILD=1; shift ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing required tool: $1" >&2; exit 1; }; }
need git; need python3; need curl

if [ "$SKIP_RUNTIME_BUILD" = 0 ] && [ ! -x "$HOST_TOOLCHAIN/bin/lean" -o ! -d "$CORE_LIB_DIR" -o ! -d "$CORE_SRC_DIR" ]; then
  echo "==> Runtime/core artifacts missing; building the Android Lean runtime first (this takes a while)"
  bash "$ROOT/scripts/build-release.sh" --build-dir "$ROOT/build" --out "$ROOT/dist"
fi
[ -x "$HOST_TOOLCHAIN/bin/lean" ] || { echo "host Lean not found at $HOST_TOOLCHAIN; set LEAN_HOST_TOOLCHAIN" >&2; exit 1; }
[ -d "$CORE_LIB_DIR/Lean" ] || { echo "stage1 Lean core libs not found at $CORE_LIB_DIR" >&2; exit 1; }
[ -d "$CORE_SRC_DIR" ] || { echo "Lean source not found at $CORE_SRC_DIR" >&2; exit 1; }

mkdir -p "$WORK" "$OUT"
MATHLIB_DIR="$WORK/mathlib4"
if [ ! -d "$MATHLIB_DIR/.git" ]; then
  echo "==> Cloning Mathlib $MATHLIB_TAG"
  git clone --depth 1 --branch "$MATHLIB_TAG" https://github.com/leanprover-community/mathlib4.git "$MATHLIB_DIR"
fi
MATHLIB_COMMIT="$(git -C "$MATHLIB_DIR" rev-parse HEAD)"

export PATH="$HOST_TOOLCHAIN/bin:$PATH"
export HOME="$WORK/home"
export MATHLIB_CACHE_DIR="$WORK/cache"
mkdir -p "$HOME" "$MATHLIB_CACHE_DIR"

echo "==> Fetching Mathlib cache (Lean $LEAN_VERSION, Mathlib $MATHLIB_COMMIT)"
(cd "$MATHLIB_DIR" && lake exe cache get)

echo "==> Building chunked Mathlib pack $PACK_ID"
python3 "$ROOT/scripts/build-mathlib-pack.py" \
  --mathlib-dir "$MATHLIB_DIR" \
  --out "$OUT" \
  --lean-bin "$HOST_TOOLCHAIN/bin/lean" \
  --lake-bin "$HOST_TOOLCHAIN/bin/lake" \
  --cache-dir "$MATHLIB_CACHE_DIR" \
  --core-lib-dir "$CORE_LIB_DIR" \
  --core-src-dir "$CORE_SRC_DIR" \
  --leantar "$HOST_TOOLCHAIN/bin/leantar" \
  --pack-id "$PACK_ID" \
  --base-url "$BASE_URL" \
  --mathlib-tag "$MATHLIB_TAG" \
  --mathlib-commit "$MATHLIB_COMMIT"

echo "Pack is ready in $OUT"
