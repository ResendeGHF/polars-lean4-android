# polars-lean4-android

A self-contained, offline Lean 4 runtime for `arm64-v8a` Android devices, consumed by
Polars Notes as a git submodule. It cross-compiles Lean 4 (runtime, Core/Std libraries and the
`lean --server` LSP executable) with the Android NDK and packages the pieces Polars Notes
installs into its APK.

## What it produces

Running the release build creates:

```
dist/
  arm64-v8a/
    liblean.so            # lean --server executable, extracted by Android from jniLibs
    libleanshared.so      # Lean shared runtime (plus any needed sibling .so files)
    ...
  assets/lean/olean.zip   # Core Lean 4 + Std .olean/.ilean files (bounded extraction in app)
  manifest.json           # Lean version, ABI, sizes and SHA-256 checksums
```

Polars Notes reads these from `polars-lean4-android/dist/` when present (`app/build.gradle.kts`
adds the directories to `jniLibs`/`assets`), or `--install-to` copies them into
`app/src/main/jniLibs/arm64-v8a` and `app/src/main/assets/lean` in a checkout.

## Pinned versions

- Lean 4: **v4.37.1** (the latest stable release at project start)
- Android NDK: **27.0.12077973** (matching Polars Notes)
- Android API level: **34**
- ABI: **arm64-v8a**
- Libraries: Core Lean 4 + Std only. Mathlib is intentionally not bundled; it is a later
  opt-in download.

## Local build

Requirements: Android NDK, CMake 3.25+, Ninja, GNU make, pkg-config, git, Python 3, curl, zstd, tar, and ~12 GB free disk.
The script uses the NDK's bundled GNU make when needed and downloads a host Lean v4.37.1
stage0 toolchain to drive the cross-compilation if `LEAN_HOST_TOOLCHAIN` is not set.

```bash
export ANDROID_NDK_HOME=/path/to/android-ndk/27.0.12077973
./scripts/build-release.sh --install-to ../app
```

The heavy stage1 build compiles roughly 5,000 Lean modules and can take a long time.

## CI

`.github/workflows/release.yml` runs the same build on `workflow_dispatch` and on version tags,
uploads the raw artifacts, and attaches `polars-lean4-android-dist.tar.gz` to a GitHub Release.
Polars Notes' release APK should be built with `dist/` populated (extract the release asset into
this submodule).

## Runtime notes

- Lean is built with GMP 6.3.0 (`USE_GMP=ON`) so its `.olean` bignum encoding matches the host
  stage0 toolchain; `libgmp.so` is packaged next to the other native libraries.
- The `lean --server` process is started with `LEAN_PATH` pointing at the extracted Core/Std
  oleans, `LEAN_HOME` at the runtime directory, `TZ` at a bundled UTC TZif file (Android has no
  `/etc/localtime`), and `LD_LIBRARY_PATH` at the app's native library directory.
- Polars Notes speaks LSP directly over the process's stdio (Content-Length framing); no
  loopback WebSocket, Termux, or server URL is required.
- Android 11+ requires `android:allowNativeHeapPointerTagging="false"` in the host app manifest
  because Lean boxes values in the top byte of heap pointers.

## Tests

`tests/smoke.lean` is a Core-only theorem that must elaborate; `tests/sorry.lean` and
`tests/error.lean` are negative cases used by the host app's verification tests.

## License

Apache-2.0. See `LICENSE` and `NOTICE.md`.
