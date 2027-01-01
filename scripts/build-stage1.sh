#!/usr/bin/env bash
#
# Cross-compile Lean 4 (runtime + stdlib + compiler) for aarch64-linux-android.
#
# Produces an Android libleanshared.so and a lean binary. Needs a HOST Lean of the
# same version to drive the build: Lean is written in Lean, and a cross-compiled
# stage0 cannot run on the build machine.
#
#   ./scripts/build-stage1.sh [--ndk PATH] [--host-toolchain PATH] [--gmp-prefix PATH]

set -euo pipefail

LEAN_VERSION="4.37.1"
LIBUV_VERSION="v1.53.0"
OPENSSL_VERSION="openssl-3.5.0"
API="34"
ABI="arm64-v8a"
NDK="${ANDROID_NDK_HOME:-/opt/homebrew/share/android-ndk}"
HOST_TOOLCHAIN="${LEAN_HOST_TOOLCHAIN:-$HOME/.elan/toolchains/leanprover--lean4---v$LEAN_VERSION}"
BUILD="${BUILD_DIR:-build-stage1}"
GMP_PREFIX="${GMP_PREFIX:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --ndk) NDK="$2"; shift 2 ;;
    --host-toolchain) HOST_TOOLCHAIN="$2"; shift 2 ;;
    --build-dir) BUILD="$2"; shift 2 ;;
    --gmp-prefix) GMP_PREFIX="$2"; shift 2 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

say() { printf '\n\033[1m==> %s\033[0m\n' "$1"; }
die() { printf '\033[31merror:\033[0m %s\n' "$1" >&2; exit 1; }

[ -d "$NDK" ] || die "NDK not found at $NDK"
[ -x "$HOST_TOOLCHAIN/bin/lean" ] || die "no host Lean at $HOST_TOOLCHAIN/bin/lean (elan toolchain for v$LEAN_VERSION)"

# The NDK bundles GNU make; OpenSSL's Configure step needs it even when the host lacks make.
NDK_MAKE_BIN="$(find "$NDK/prebuilt" -maxdepth 4 -type f -name make 2>/dev/null | head -1 || true)"
if [ -n "$NDK_MAKE_BIN" ]; then export PATH="$(dirname "$NDK_MAKE_BIN"):$PATH"; fi

HOSTTAG="$(ls "$NDK/toolchains/llvm/prebuilt" | head -1)"
BIN="$NDK/toolchains/llvm/prebuilt/$HOSTTAG/bin"
SYSROOT="$BIN/../sysroot"
TOOLCHAIN="$NDK/build/cmake/android.toolchain.cmake"

mkdir -p "$BUILD"; BUILD="$(cd "$BUILD" && pwd)"

say "Configuration"
echo "  NDK:   $NDK"
echo "  host:  $HOST_TOOLCHAIN"
echo "  out:   $BUILD"

say "Fetching sources"
[ -d "$BUILD/lean4" ]  || git clone --depth 1 --branch "v$LEAN_VERSION" https://github.com/leanprover/lean4 "$BUILD/lean4" 2>&1 | tail -1
[ -d "$BUILD/libuv" ]  || git clone --depth 1 --branch "$LIBUV_VERSION" https://github.com/libuv/libuv "$BUILD/libuv" 2>&1 | tail -1
[ -d "$BUILD/openssl" ]|| git clone --depth 1 --branch "$OPENSSL_VERSION" https://github.com/openssl/openssl "$BUILD/openssl" 2>&1 | tail -1

say "Building libuv"
if [ ! -f "$BUILD/libuv-build/libuv.a" ]; then
  cmake -S "$BUILD/libuv" -B "$BUILD/libuv-build" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" -DANDROID_ABI="$ABI" \
    -DANDROID_PLATFORM="android-$API" -DCMAKE_BUILD_TYPE=Release \
    -DLIBUV_BUILD_TESTS=OFF -DBUILD_TESTING=OFF > "$BUILD/libuv.log" 2>&1 \
    && cmake --build "$BUILD/libuv-build" >> "$BUILD/libuv.log" 2>&1 || die "libuv failed, see $BUILD/libuv.log"
fi

say "Building OpenSSL"
if [ ! -f "$BUILD/openssl-install/lib/libcrypto.a" ]; then
  ( cd "$BUILD/openssl" && ANDROID_NDK_ROOT="$NDK" PATH="$BIN:$PATH" \
      ./Configure android-arm64 -D__ANDROID_API__=$API no-shared no-tests \
      --prefix="$BUILD/openssl-install" > "$BUILD/openssl.log" 2>&1 \
    && ANDROID_NDK_ROOT="$NDK" PATH="$BIN:$PATH" make -j8 PERL="$(command -v perl)" >> "$BUILD/openssl.log" 2>&1 \
    && PATH="$BIN:$PATH" make install_dev PERL="$(command -v perl)" >> "$BUILD/openssl.log" 2>&1 ) || die "openssl failed, see $BUILD/openssl.log"
fi

say "Preparing GMP 6.3.0"
# Lean 4.37.1 requires GMP >= 6.3.0; its .olean header records whether GMP bignum
# encoding is enabled, and the host stage0 toolchain was built with GMP. Building
# stage1 with USE_GMP=OFF produces incompatible .olean files ("incompatible header").
# Use a prebuilt arm64 Android GMP 6.3.0 package (headers + libgmp.so) unless
# --gmp-prefix/GMP_PREFIX points at another prefix.
if [ -z "$GMP_PREFIX" ]; then
  GMP_PREFIX="$BUILD/gmp-install"
  if [ ! -f "$GMP_PREFIX/include/gmp.h" ] || [ ! -f "$GMP_PREFIX/lib/libgmp.so" ]; then
    GMP_DEB="$BUILD/libgmp_6.3.0-2_aarch64.deb"
    GMP_SHA256="5a3c1325638946ca212ddcb89bffb2c4459b4c90757d6e69f820e176534037fa"
    if [ ! -f "$GMP_DEB" ]; then
      curl -fL --retry 3 -o "$GMP_DEB" \
        "https://packages.termux.dev/apt/termux-main/pool/main/libg/libgmp/libgmp_6.3.0-2_aarch64.deb" \
        || die "failed to download GMP 6.3.0"
    fi
    echo "$GMP_SHA256  $GMP_DEB" | sha256sum -c - >/dev/null \
      || die "GMP package checksum mismatch"
    rm -rf "$BUILD/gmp-extract"
    mkdir -p "$BUILD/gmp-extract"
    ( cd "$BUILD/gmp-extract" && "$BIN/llvm-ar" x "$GMP_DEB" && tar -xf data.tar.xz ) \
      || die "failed to extract GMP package"
    mkdir -p "$GMP_PREFIX/include" "$GMP_PREFIX/lib"
    cp "$BUILD/gmp-extract/data/data/com.termux/files/usr/include/gmp.h" "$GMP_PREFIX/include/gmp.h" \
      || die "gmp.h missing from GMP package"
    cp "$BUILD/gmp-extract/data/data/com.termux/files/usr/lib/libgmp.so" "$GMP_PREFIX/lib/libgmp.so" \
      || die "libgmp.so missing from GMP package"
  fi
fi
[ -f "$GMP_PREFIX/include/gmp.h" ] || die "gmp.h not found under $GMP_PREFIX"
[ -f "$GMP_PREFIX/lib/libgmp.so" ] || die "libgmp.so not found under $GMP_PREFIX"
echo "  GMP:   $GMP_PREFIX"

say "Writing cross-compilation shims"
# LEAN_CC takes a single executable path, so the target, sysroot, libuv headers and
# -fPIC cannot ride alongside it. Lake invokes $LEAN_CC directly rather than through
# leanc.sh, and Lean's CMake never folds CMAKE_C_FLAGS into it, so without this the
# NDK's --target/--sysroot never arrive and every object fails on sys/cdefs.h.
# -ffunction-sections/-fdata-sections put every function and datum in its own
# section, which is what lets a later --gc-sections drop the ones nothing reaches.
# -fvisibility=hidden keeps them out of the dynamic symbol table: .dynsym and
# .dynstr are ~29 MB of the shipped library, almost all of it names for exports an
# application never calls.
cat > "$BUILD/ndk-cc.sh" <<EOF
#!/usr/bin/env bash
exec $BIN/clang --target=aarch64-linux-android$API --sysroot=$SYSROOT -fPIC \
  -ffunction-sections -fdata-sections -fvisibility=hidden \
  -I $BUILD/libuv/include "\$@"
EOF
chmod +x "$BUILD/ndk-cc.sh"

# Lake's bootstrap path picks libtool from System.Platform.isOSX, which reports the
# platform Lake itself was built for, not the target. On a macOS host that hands
# BSD libtool a set of ELF objects it cannot archive.
mkdir -p "$BUILD/shim"
cat > "$BUILD/shim/libtool" <<EOF
#!/usr/bin/env bash
AR="$BIN/llvm-ar"
out=""; filelist=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -static) shift ;;
    -o) out="\$2"; shift 2 ;;
    -filelist) filelist="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
rm -f "\$out"
exec "\$AR" rcs "\$out" @"\$filelist"
EOF
chmod +x "$BUILD/shim/libtool"

# Stage1 re-runs find_package and would otherwise resolve the HOST libuv.
mkdir -p "$BUILD/pkgcfg"
cat > "$BUILD/pkgcfg/libuv.pc" <<EOF
prefix=$BUILD/libuv
libdir=$BUILD/libuv-build
includedir=$BUILD/libuv/include
Name: libuv
Description: libuv for Android
Version: 1.53.0
Libs: -L\${libdir} -luv
Cflags: -I\${includedir}
EOF

# GMP version discovery goes through pkg-config, and cross-compiling makes CMake
# ignore host include/library search paths; the paths are also passed explicitly
# to the root configure below.
cat > "$BUILD/pkgcfg/gmp.pc" <<EOF
prefix=$GMP_PREFIX
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include
Name: gmp
Description: GNU MP arbitrary precision arithmetic for Android
Version: 6.3.0
Libs: -L\${libdir} -lgmp
Cflags: -I\${includedir}
EOF

# The build looks for <host>/lib/lean/libLake_shared.so, but elan ships .dylib on
# macOS. Additive symlinks, nothing overwritten.
for d in libLake_shared libInit_shared libleanshared libleanshared_1 libleanshared_2; do
  if [ -f "$HOST_TOOLCHAIN/lib/lean/$d.dylib" ] && [ ! -e "$HOST_TOOLCHAIN/lib/lean/$d.so" ]; then
    ln -s "$d.dylib" "$HOST_TOOLCHAIN/lib/lean/$d.so"
  fi
done

say "Patching stdlib.make.in for LEAN_CC"
# One-line upstream change: let the build supply a LEAN_CC wrapper.
MK="$BUILD/lean4/src/stdlib.make.in"
if ! grep -q "LEAN_CC_EXE" "$MK"; then
  python3 - "$MK" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old='ifeq "${USE_LAKE}" "ON"\n  export LEAN_CC=${CMAKE_C_COMPILER}'
new='ifneq "${LEAN_CC_EXE}" ""\n  export LEAN_CC=${LEAN_CC_EXE}\nelse ifeq "${USE_LAKE}" "ON"\n  export LEAN_CC=${CMAKE_C_COMPILER}'
assert old in s, "stdlib.make.in shape changed"
open(p,'w').write(s.replace(old,new,1))
PY
fi

# Lean 4.35+ builds bundled cadical with a direct make invocation that bypasses the
# CMake toolchain file; pass the Android target/sysroot explicitly in CXXFLAGS and
# let its link step see those flags too.
CADICAL_MK="$BUILD/lean4/src/cadical.mk"
if [ -f "$CADICAL_MK" ] && ! grep -q '$(CXXFLAGS) $(LDFLAGS)' "$CADICAL_MK"; then
  python3 - "$CADICAL_MK" <<'PYEOF'
import sys
p=sys.argv[1]; s=open(p).read()
old='$(CXX) -o $@ $^ $(LDFLAGS)'
new='$(CXX) -o $@ $^ $(CXXFLAGS) $(LDFLAGS)'
assert old in s, "cadical.mk link rule shape changed"
open(p,'w').write(s.replace(old,new,1))
PYEOF
fi

# Android 11+ tags native heap pointers in the top byte; Lean boxes values there, so the
# spawned lean --server executable must disable bionic heap tagging before lean_main starts.
LEAN_SHELL="$BUILD/lean4/src/shell/lean.cpp"
if [ -f "$LEAN_SHELL" ] && ! grep -q 'M_BIONIC_SET_HEAP_TAGGING_LEVEL' "$LEAN_SHELL"; then
  python3 - "$LEAN_SHELL" <<'PYEOF'
import sys
p=sys.argv[1]; s=open(p).read()
old='extern "C" int lean_main(int argc, char ** argv);\n\nint main(int argc, char ** argv) {\n    return lean_main(argc, argv);\n}'
new='''#if defined(__ANDROID__)
#include <malloc.h>
#endif

extern "C" int lean_main(int argc, char ** argv);

int main(int argc, char ** argv) {
#if defined(__ANDROID__)
    // Android 11+ tags native heap pointers in the top byte; Lean boxes values there, so
    // disable bionic heap tagging (and its tag checks) before Lean touches the allocator.
    mallopt(M_BIONIC_SET_HEAP_TAGGING_LEVEL, M_HEAP_TAGGING_LEVEL_NONE);
#endif
    return lean_main(argc, argv);
}'''
assert old in s, "lean shell main shape changed"
open(p,'w').write(s.replace(old,new,1))
PYEOF
fi

# Android's /dev/urandom read returns EFAULT in a spawned app process; use bionic's
# arc4random_buf for IO.getRandomBytes (executed by Lean's Init stdGenRef initializer).
IO_CPP="$BUILD/lean4/src/runtime/io.cpp"
if [ -f "$IO_CPP" ] && ! grep -q 'arc4random_buf' "$IO_CPP"; then
  python3 - "$IO_CPP" <<'PYEOF'
import sys
p=sys.argv[1]; s=open(p).read()
old='''    if (lean_alloc_sarray_would_overflow(1, nbytes)) {
        return io_result_mk_error(decode_io_error(ENOMEM, NULL));
    }

#if !defined(LEAN_WINDOWS)'''
new='''    if (lean_alloc_sarray_would_overflow(1, nbytes)) {
        return io_result_mk_error(decode_io_error(ENOMEM, NULL));
    }

#if defined(__ANDROID__)
    // Android's /dev/urandom read from a spawned app process returns EFAULT here; bionic's
    // arc4random_buf uses the platform CSPRNG directly and is always available.
    obj_res r = lean_alloc_sarray(1, 0, nbytes);
    arc4random_buf(lean_sarray_cptr(r), nbytes);
    lean_sarray_set_size(r, nbytes);
    return io_result_mk_ok(r);
#endif

#if !defined(LEAN_WINDOWS)'''
assert old in s, "io.cpp random shape changed"
open(p,'w').write(s.replace(old,new,1))
PYEOF
fi

say "Configuring stage1"
rm -rf "$BUILD/stage"
PKG_CONFIG_PATH="$BUILD/pkgcfg" PKG_CONFIG_LIBDIR="$BUILD/pkgcfg" \
cmake -S "$BUILD/lean4" -B "$BUILD/stage" \
  -DSTAGE1_PREV_STAGE="$HOST_TOOLCHAIN" \
  -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" -DANDROID_ABI="$ABI" -DANDROID_PLATFORM="android-$API" \
  -DUSE_MIMALLOC=OFF -DUSE_GMP=ON \
  -DGMP_INCLUDE_DIR="$GMP_PREFIX/include" \
  -DGMP_LIBRARIES="$GMP_PREFIX/lib/libgmp.so" \
  -DCMAKE_BUILD_TYPE=Release \
  -DSTAGE1_LEAN_CC_EXE="$BUILD/ndk-cc.sh" \
  -DSTAGE1_OPENSSL_ROOT_DIR="$BUILD/openssl-install" \
  -DSTAGE1_OPENSSL_USE_STATIC_LIBS=ON \
  -DSTAGE1_OPENSSL_CRYPTO_LIBRARY="$BUILD/openssl-install/lib/libcrypto.a" \
  -DSTAGE1_OPENSSL_SSL_LIBRARY="$BUILD/openssl-install/lib/libssl.a" \
  -DSTAGE1_OPENSSL_INCLUDE_DIR="$BUILD/openssl-install/include" \
  -DSTAGE1_LEANC_EXTRA_CC_FLAGS="--target=aarch64-linux-android$API --sysroot=$SYSROOT -fPIC -ffunction-sections -fdata-sections -fvisibility=hidden -I$BUILD/libuv/include" \
  -DSTAGE1_LEAN_EXTRA_LINKER_FLAGS="-Wl,--gc-sections" \
  -DCADICAL_EXTRA_CXX_FLAGS="--target=aarch64-linux-android$API --sysroot=$SYSROOT -fPIC" \
  > "$BUILD/configure.log" 2>&1 || die "configure failed, see $BUILD/configure.log"

say "Building stage1 (long; 5k modules)"
# `lake` is a host build tool and does not link for Android; the libraries below are
# what matters, so its failure at the very end is expected and not fatal.
( cd "$BUILD/stage" && PATH="$BUILD/shim:$PATH" \
    PKG_CONFIG_PATH="$BUILD/pkgcfg" PKG_CONFIG_LIBDIR="$BUILD/pkgcfg" \
    make stage1 -j8 > "$BUILD/build.log" 2>&1 ) || true

SO="$BUILD/stage/stage1/lib/lean/libleanshared.so"
[ -f "$SO" ] || die "libleanshared.so was not produced, see $BUILD/build.log"

say "Result"
echo "  modules built: $(grep -c '✔' "$BUILD/build.log" || echo '?')"
echo "  $SO"
file "$SO" | sed 's/^.*: /  /'
echo
echo "  Next: https://github.com/saviorand/lean-android-compose builds an app on this."
