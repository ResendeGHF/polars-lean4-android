# Notices

`polars-lean4-android` packages Lean 4 and its Core/Std libraries for Android arm64-v8a.

- Lean 4 is Copyright (c) Lean FRO, LLC and contributors, licensed under Apache-2.0.
- The initial Android cross-compilation recipe and portability findings are derived from
  [saviorand/lean4-android](https://github.com/saviorand/lean4-android), licensed under Apache-2.0.
- libuv and OpenSSL are fetched and statically linked by the build recipe under their respective
  licenses (MIT and Apache-2.0).
- GMP 6.3.0 is linked dynamically into `libleanshared.so`. The Android arm64 headers and
  `libgmp.so` come from the Termux `libgmp` package (GNU LGPLv3 / GPLv2; source at
  <https://gmplib.org/>).
- The minimal UTC TZif file in `assets/UTC` is derived from the IANA time zone database
  (public domain).

The release manifest records the pinned Lean version and artifact checksums.
