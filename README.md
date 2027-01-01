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


## Optional Mathlib pack

`scripts/build-mathlib-pack.sh` builds a full Mathlib v4.37.1 pack (plus the matching Lean/Lake
modules) and writes `dist-mathlib/`:

```
dist-mathlib/
  mathlib-v4.37.1-pack1-000.pack ... -004.pack   # 128 MiB leangz .ltar containers
  manifest.json          # module import graph, chunks, offsets, artifact paths
  meta.json              # small download/status metadata
  mathlib-v4.37.1-pack1-sources.zip  # optional .lean sources for go-to-definition (~111 MB)
  LICENSE-Mathlib
```

The app downloads those files from the release tag matching the pack id, verifies every chunk
against the manifest bundled in the APK, and unpacks only the imported module closure with the
bundled `libleantar.so`. To publish a new pack, push a tag such as
`mathlib-v4.37.1-pack1` (or run the **Build optional Mathlib pack** workflow with a pack id) and
copy `manifest.json`/`meta.json` into the parent app's `app/src/main/assets/lean/`. The workflow
builds the Android Lean runtime first so the Lean/Lake core modules come from the same pinned
source.

To build locally when a stage1 build already exists:

```
./scripts/build-mathlib-pack.sh --skip-runtime-build   --host-toolchain "$PWD/build/host-lean"   --core-lib-dir "$PWD/build/stage1/stage/stage1/lib/lean"   --core-src-dir "$PWD/build/stage1/lean4/src"
```
