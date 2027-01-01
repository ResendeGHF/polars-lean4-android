#!/usr/bin/env bash
# Package a completed stage1 build into dist/arm64-v8a and dist/assets/lean.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD=""
OUT="$ROOT/dist"
NDK="${ANDROID_NDK_HOME:-}"
GMP_PREFIX="${GMP_PREFIX:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --stage) BUILD="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --ndk) NDK="$2"; shift 2 ;;
    --gmp) GMP_PREFIX="$2"; shift 2 ;;
    -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[ -n "$BUILD" ] && [ -d "$BUILD" ] || { echo "missing --stage directory" >&2; exit 1; }
BIN="$BUILD/bin/lean"
LIBDIR="$BUILD/lib/lean"
[ -x "$BIN" ] || { echo "error: $BIN not found" >&2; exit 1; }
[ -f "$LIBDIR/libleanshared.so" ] || { echo "error: $LIBDIR/libleanshared.so not found" >&2; exit 1; }

JNI="$OUT/arm64-v8a"
ASSET="$OUT/assets/lean"
rm -rf "$OUT"
mkdir -p "$JNI" "$ASSET"

echo "==> Packaging liblean.so and shared libraries"
cp "$BIN" "$JNI/liblean.so"
[ -f "$LIBDIR/libleanshared.so" ] && cp "$LIBDIR/libleanshared.so" "$JNI/libleanshared.so"
# Lean's cache unpacker (static arm64 executable). The app runs it as libleantar.so to materialize
# only the Mathlib modules imported by the current file.
[ -f "$BUILD/bin/leantar" ] && cp "$BUILD/bin/leantar" "$JNI/libleantar.so"

READELF=""
if [ -n "$NDK" ] && [ -d "$NDK" ]; then
  READELF="$(find "$NDK/toolchains/llvm/prebuilt" -path '*/bin/llvm-readelf' | head -1 || true)"
fi

copy_needed() {
  local elf="$1"
  [ -n "$READELF" ] && [ -x "$READELF" ] || return 0
  "$READELF" -d "$elf" 2>/dev/null | awk '/NEEDED/{gsub(/[\[\]]/,"",$NF); print $NF}' | while read -r lib; do
    [ -n "$lib" ] || continue
    [ -f "$JNI/$lib" ] && continue
    for dir in \
      "$LIBDIR" \
      "$BUILD/../../libuv-build" \
      "$BUILD/../../libuv" \
      "$BUILD/../../openssl-install/lib" \
      "$GMP_PREFIX/lib" \
      "$BUILD/../../gmp-install/lib" \
      "$BUILD/../../../gmp-install/lib" \
      "$BUILD/../../../libuv-build" \
      "$BUILD/../../../stage/stage1/lib/lean" \
      "$BUILD/../../../stage/stage1/lib" \
      "$(find "${NDK:-/nonexistent}/toolchains/llvm/prebuilt" -path '*/sysroot/usr/lib/aarch64-linux-android' -type d 2>/dev/null | head -1)"; do
      if [ -f "$dir/$lib" ]; then
        cp "$dir/$lib" "$JNI/$lib"
        break
      fi
    done
  done
}

copy_needed "$BIN"
[ -f "$JNI/libleanshared.so" ] && copy_needed "$JNI/libleanshared.so"
# Follow any newly copied dependency (e.g. libc++_shared.so).
for f in "$JNI"/*.so; do
  [ -f "$f" ] && copy_needed "$f"
done
chmod 755 "$JNI"/*.so

# Fail the package if a bundled ELF needs a non-system shared library we did not copy.
if [ -n "$READELF" ] && [ -x "$READELF" ]; then
  missing=""
  for f in "$JNI"/*.so; do
    [ -f "$f" ] || continue
    while read -r lib; do
      [ -n "$lib" ] || continue
      case "$lib" in
        libc.so|libm.so|libdl.so|liblog.so|libandroid.so|libz.so) continue ;;
      esac
      [ -f "$JNI/$lib" ] || missing="$missing $lib"
    done < <("$READELF" -d "$f" 2>/dev/null | awk '/NEEDED/{gsub(/[\[\]]/,"",$NF); print $NF}')
  done
  if [ -n "$missing" ]; then
    echo "error: missing NEEDED shared libraries:$missing" >&2
    exit 1
  fi
fi

# Strip debug symbols where the NDK toolchain provides llvm-strip; keep dynamic symbols.
STRIP=""
if [ -n "$NDK" ] && [ -d "$NDK" ]; then
  STRIP="$(find "$NDK/toolchains/llvm/prebuilt" -path '*/bin/llvm-strip' | head -1 || true)"
fi
if [ -n "$STRIP" ] && [ -x "$STRIP" ]; then
  for f in "$JNI"/*.so; do
    [ -f "$f" ] && "$STRIP" --strip-unneeded "$f" 2>/dev/null || true
  done
  chmod 755 "$JNI"/*.so
fi

echo "==> Packaging Core/Std oleans"
python3 - "$LIBDIR" "$ASSET/olean.zip" <<'PY'
import os, sys, zipfile
libdir, out = sys.argv[1], sys.argv[2]
roots = ["Init", "Std"]
exts = (".olean", ".ilean", ".olean.server", ".olean.private")
count = 0
with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as z:
    for root in roots:
        base = os.path.join(libdir, root)
        if os.path.isdir(base):
            for dp, _, files in os.walk(base):
                for f in sorted(files):
                    if not f.endswith(exts):
                        continue
                    p = os.path.join(dp, f)
                    arc = os.path.join("lib", "lean", os.path.relpath(p, libdir))
                    z.write(p, arc); count += 1
        elif os.path.isfile(base):
            z.write(base, os.path.join("lib", "lean", root)); count += 1
    # Top-level Init/Std modules also need their .olean.server / .olean.private companions
    # (Lean's LSP server opens Init.olean.server for the prelude).
    for name in sorted(os.listdir(libdir)):
        if not (name.startswith("Init.") or name.startswith("Std.")):
            continue
        if not name.endswith(exts):
            continue
        p = os.path.join(libdir, name)
        if os.path.isfile(p):
            z.write(p, os.path.join("lib", "lean", name)); count += 1
    if count == 0:
        raise SystemExit("no Core/Std olean files found under " + libdir)
print(f"packaged {count} Core/Std library files")
PY

# Minimal TZif database for UTC: Lean's LSP watchdog reads the local timezone via TZ;
# Android has no /etc/localtime, so the app points TZ at this file.
cp "$ROOT/assets/UTC" "$ASSET/UTC"

echo "==> Writing manifest and checksums"
python3 - "$OUT" <<'PY'
import hashlib, json, os, sys, time
out = sys.argv[1]
files = []
for dp, _, names in os.walk(out):
    for n in sorted(names):
        if n == "manifest.json":
            continue
        p = os.path.join(dp, n)
        rel = os.path.relpath(p, out).replace(os.sep, "/")
        h = hashlib.sha256()
        with open(p, "rb") as f:
            for chunk in iter(lambda: f.read(1024 * 1024), b""):
                h.update(chunk)
        files.append({"path": rel, "bytes": os.path.getsize(p), "sha256": h.hexdigest()})
files.sort(key=lambda x: x["path"])
manifest = {
    "format": "polars-lean4-android",
    "version": 1,
    "lean_version": "4.37.1",
    "toolchain": "leanprover/lean4:v4.37.1",
    "abi": "arm64-v8a",
    "android_api": 34,
    "libraries": ["Init", "Std"],
    "mathlib": False,
    "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "files": files,
}
text = json.dumps(manifest, indent=2) + "\n"
with open(os.path.join(out, "manifest.json"), "w") as f:
    f.write(text)
# Also ship the manifest inside assets so the app can inspect the bundled runtime version.
os.makedirs(os.path.join(out, "assets", "lean"), exist_ok=True)
with open(os.path.join(out, "assets", "lean", "manifest.json"), "w") as f:
    f.write(text)
print(f"manifest lists {len(files)} files")
PY

echo "Packaged into $OUT"
