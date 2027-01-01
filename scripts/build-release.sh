#!/usr/bin/env bash
# Build the full arm64-v8a Lean 4 runtime and package it into dist/.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LEAN_VERSION="4.37.1"
NDK="${ANDROID_NDK_HOME:-}"
BUILD="${LEAN4_ANDROID_BUILD:-$ROOT/build}"
HOST_TOOLCHAIN="${LEAN_HOST_TOOLCHAIN:-}"
INSTALL_TO=""
OUT="$ROOT/dist"

while [ $# -gt 0 ]; do
  case "$1" in
    --ndk) NDK="$2"; shift 2 ;;
    --host-toolchain) HOST_TOOLCHAIN="$2"; shift 2 ;;
    --build-dir) BUILD="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --install-to) INSTALL_TO="$2"; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing required tool: $1" >&2; exit 1; }; }
need git; need curl; need python3; need tar; need zstd

if [ -z "$NDK" ]; then
  SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
  if [ -z "$SDK" ] && [ -f "$ROOT/../local.properties" ]; then
    SDK="$(sed -n 's/^sdk.dir=//p' "$ROOT/../local.properties" | head -1)"
  fi
  [ -n "$SDK" ] && [ -d "$SDK/ndk" ] && NDK="$(find "$SDK/ndk" -maxdepth 1 -mindepth 1 -type d | sort -V | tail -1)"
fi
[ -n "$NDK" ] && [ -d "$NDK" ] || { echo "Android NDK not found; set ANDROID_NDK_HOME or --ndk" >&2; exit 1; }
# NDK ships make; put it on PATH for OpenSSL's Configure step if the host lacks it.
NDK_MAKE_BIN="$(find "$NDK/prebuilt" -maxdepth 4 -type f -name make 2>/dev/null | head -1 || true)"
if [ -n "$NDK_MAKE_BIN" ]; then PATH="$(dirname "$NDK_MAKE_BIN"):$PATH"; export PATH; fi
SDK_ROOT="$(dirname "$NDK")/.."
if ! command -v cmake >/dev/null 2>&1; then
  for d in "$SDK_ROOT/cmake"/*/bin; do [ -x "$d/cmake" ] && PATH="$d:$PATH"; done
fi
if ! command -v ninja >/dev/null 2>&1; then
  for d in "$SDK_ROOT/cmake"/*/bin; do [ -x "$d/ninja" ] && PATH="$d:$PATH"; done
fi
export PATH
need cmake; need ninja; need make
# Lean 4.35+ uses CMake's `block()` command (CMake 3.25+).
CMAKE_VER="$(cmake --version | awk 'NR==1{print $3}')"
if [ "$(printf '%s\n' "3.25.0" "$CMAKE_VER" | sort -V | head -1)" != "3.25.0" ]; then
  echo "error: CMake 3.25+ required for Lean v$LEAN_VERSION (found $CMAKE_VER)" >&2
  exit 1
fi

mkdir -p "$BUILD"
BUILD="$(cd "$BUILD" && pwd)"

HOST_DIR="$BUILD/host-lean"
if [ -z "$HOST_TOOLCHAIN" ]; then
  if [ -x "$HOME/.elan/toolchains/leanprover--lean4---v$LEAN_VERSION/bin/lean" ]; then
    HOST_TOOLCHAIN="$HOME/.elan/toolchains/leanprover--lean4---v$LEAN_VERSION"
  elif [ -x "$HOST_DIR/bin/lean" ]; then
    HOST_TOOLCHAIN="$HOST_DIR"
  else
    HOST_TOOLCHAIN="$HOST_DIR"
    mkdir -p "$HOST_DIR"
    ARCHIVE="$BUILD/lean-$LEAN_VERSION-linux.tar.zst"
    if [ ! -f "$ARCHIVE" ]; then
      echo "==> Downloading host Lean v$LEAN_VERSION"
      curl -fL --retry 3 -o "$ARCHIVE" \
        "https://github.com/leanprover/lean4/releases/download/v$LEAN_VERSION/lean-$LEAN_VERSION-linux.tar.zst"
    fi
    tar --use-compress-program=unzstd -xf "$ARCHIVE" -C "$HOST_DIR" --strip-components=1
  fi
fi
[ -x "$HOST_TOOLCHAIN/bin/lean" ] || { echo "host Lean not found at $HOST_TOOLCHAIN" >&2; exit 1; }

STAGE_BUILD="$BUILD/stage1"
echo "==> Building Lean $LEAN_VERSION stage1 for arm64-v8a"
bash "$ROOT/scripts/build-stage1.sh" --ndk "$NDK" --host-toolchain "$HOST_TOOLCHAIN" --build-dir "$STAGE_BUILD"
GMP_PREFIX="${GMP_PREFIX:-$STAGE_BUILD/gmp-install}"

STAGE="$STAGE_BUILD/stage/stage1"
[ -x "$STAGE/bin/lean" ] || { echo "stage1/bin/lean missing; check $STAGE_BUILD/build.log" >&2; exit 1; }

echo "==> Packaging dist"
bash "$ROOT/scripts/package-release.sh" --stage "$STAGE" --out "$OUT" --ndk "$NDK" --gmp "$GMP_PREFIX"

if [ -n "$INSTALL_TO" ]; then
  APP="$(cd "$INSTALL_TO" && pwd)"
  mkdir -p "$APP/src/main/jniLibs/arm64-v8a" "$APP/src/main/assets/lean"
  cp "$OUT"/arm64-v8a/*.so "$APP/src/main/jniLibs/arm64-v8a/"
  cp "$OUT"/assets/lean/. "$APP/src/main/assets/lean/" -r
  echo "Installed runtime into $APP"
fi
