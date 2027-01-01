#!/usr/bin/env python3
"""Build a chunked, lazily-extractable Mathlib pack from a prepared Mathlib checkout.

The input checkout must have its Mathlib cache extracted (`lake exe cache get`) for the pinned
v4.37.1 toolchain.  The pack reuses Mathlib's own compressed `.ltar` files (Lean's leangz format
gives a ~13x reduction instead of the ~3.5x from plain zstd), concatenated into 128 MiB chunks.
`manifest.json` records each module's slice of a chunk, its transitive-import graph and the small
set of library files it contains.  The Android app extracts only the transitive imports of the
user's file, using the bundled arm64 `leantar` executable.

The runtime keeps `.olean`, `.olean.private`, `.olean.server`, `.ilean`, `.ir` and `.ir.sig`.
Lean 4.37 needs the `.ir` parts to execute imported module initializers even during plain
elaboration; `.trace`, `.hash` and `.c` are dropped.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import zipfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

CORE_ROOTS = {"Init", "Lean", "Std", "Lake"}
# Build-tool modules in Mathlib's build directory that are not part of the library cache.
NON_PACK_ROOTS = {"Cache"}
ARTIFACT_SUFFIXES = (".olean", ".olean.private", ".olean.server", ".ilean", ".ir", ".ir.sig")
LEAN_GITHASH = "6be762c4573d467cf3159beda61a8e74cc269a36"
LEAN_VERSION = "4.37.1"
DEFAULT_PACK_ID = f"mathlib-v{LEAN_VERSION}-pack1"
DEFAULT_BASE_URL = (
    "https://github.com/ResendeGHF/polars-lean4-android/releases/download/"
    f"{DEFAULT_PACK_ID}/"
)
LOOKUP_BATCH = 350


def fail(message: str) -> "NoReturn":
    raise SystemExit(f"error: {message}")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(4 * 1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def discover_modules(mathlib_dir: Path) -> dict[str, dict]:
    """Returns module -> files, source root, package build root and extraction root hint."""
    packages: list[tuple[Path, Path, str]] = [
        (mathlib_dir, mathlib_dir / ".lake/build/lib/lean", ".lake/build/lib/lean")
    ]
    packages_root = mathlib_dir / ".lake/packages"
    if packages_root.is_dir():
        for pkg in sorted(packages_root.iterdir()):
            build = pkg / ".lake/build/lib/lean"
            if build.is_dir():
                packages.append((pkg, build, f".lake/packages/{pkg.name}/.lake/build/lib/lean"))

    modules: dict[str, dict] = {}
    for source_root, build_root, root_hint in packages:
        for dirpath, _, filenames in os.walk(build_root):
            for filename in sorted(filenames):
                if not filename.endswith(".olean"):
                    continue
                full = Path(dirpath) / filename
                rel = full.relative_to(build_root)
                rel_base = rel.with_suffix("")
                module = str(rel_base).replace(os.sep, ".")
                if module.split(".", 1)[0] in (CORE_ROOTS | NON_PACK_ROOTS):
                    continue
                if module in modules:
                    fail(f"module {module} appears in both {modules[module]['source_root']} and {source_root}")
                artifacts: list[str] = []
                base = full.with_suffix("")
                for suffix in ARTIFACT_SUFFIXES:
                    path = Path(str(base) + suffix)
                    if path.is_file():
                        artifacts.append(str(rel_base) + suffix)
                if not artifacts:
                    continue
                size = sum((build_root / artifact).stat().st_size for artifact in artifacts)
                modules[module] = {
                    "source_root": source_root,
                    "build_root": build_root,
                    "root_hint": root_hint,
                    "rel_base": rel_base,
                    "files": artifacts,
                    "bytes": size,
                }
    if not modules:
        fail(f"no .olean modules found below {mathlib_dir}; run `lake exe cache get` first")
    return modules


def discover_core_modules(core_lib_dir: Path, core_src_dir: Path) -> dict[str, dict]:
    """Lean and Lake toolchain modules (needed by Mathlib imports but not bundled in the APK)."""
    modules: dict[str, dict] = {}
    for root in ("Lean", "Lake"):
        root_dir = core_lib_dir / root
        if not root_dir.is_dir():
            continue
        source_root = core_src_dir
        if root == "Lake" and (core_src_dir / "lake/Lake").is_dir():
            source_root = core_src_dir / "lake"
        for dirpath, _, filenames in os.walk(root_dir):
            for filename in sorted(filenames):
                if not filename.endswith(".olean"):
                    continue
                full = Path(dirpath) / filename
                rel = full.relative_to(core_lib_dir)
                rel_base = rel.with_suffix("")
                module = str(rel_base).replace(os.sep, ".")
                artifacts: list[str] = []
                base = full.with_suffix("")
                for suffix in ARTIFACT_SUFFIXES:
                    path = Path(str(base) + suffix)
                    if path.is_file():
                        artifacts.append(str(rel_base) + suffix)
                if not artifacts:
                    continue
                modules[module] = {
                    "source_root": source_root,
                    "build_root": core_lib_dir,
                    "root_hint": ".lake/build/lib/lean",
                    "rel_base": rel_base,
                    "files": artifacts,
                    "bytes": sum((core_lib_dir / a).stat().st_size for a in artifacts),
                    "core": True,
                }
    # Top-level modules Lean.lean / Lake.lean live beside the Lean/ and Lake/ directories.
    for root in ("Lean", "Lake"):
        full = core_lib_dir / (root + ".olean")
        if not full.is_file():
            continue
        base = core_lib_dir / root
        artifacts = [root + suffix for suffix in ARTIFACT_SUFFIXES if Path(str(base) + suffix).is_file()]
        if not artifacts:
            continue
        source_root = core_src_dir
        if root == "Lake" and (core_src_dir / "lake/Lake").is_dir():
            source_root = core_src_dir / "lake"
        modules[root] = {
            "source_root": source_root,
            "build_root": core_lib_dir,
            "root_hint": ".lake/build/lib/lean",
            "rel_base": Path(root),
            "files": artifacts,
            "bytes": sum((core_lib_dir / a).stat().st_size for a in artifacts),
            "core": True,
        }
    if not modules:
        fail(f"no Lean/Lake core modules found below {core_lib_dir}")
    return modules


def pack_core_ltars(core_modules: dict[str, dict], core_lib_dir: Path, leantar: Path, work_dir: Path) -> dict[str, Path]:
    """Pack Lean/Lake core modules into the same leangz .ltar container used by Mathlib's cache."""
    stage = work_dir / "core-stage"
    out_dir = work_dir / "core-ltars"
    out_dir.mkdir(parents=True, exist_ok=True)
    if stage.exists():
        shutil.rmtree(stage)
    stage.mkdir(parents=True)
    ltars: dict[str, Path] = {}
    tasks: list[tuple[str, Path, list[str]]] = []
    for module in sorted(core_modules):
        info = core_modules[module]
        rels = list(info["files"])
        trace_rel = str(info["rel_base"]) + ".trace"
        src_trace = core_lib_dir / trace_rel
        if not src_trace.is_file():
            fail(f"missing build trace for core module {module}: {src_trace}")
        args: list[str] = []
        for rel in [trace_rel] + rels:
            src = core_lib_dir / rel
            dst = stage / ".lake/build/lib/lean" / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            if rel == trace_rel:
                # Build traces contain absolute build paths in their logs. The trace is not used
                # at runtime, so drop the log to keep pack chunks byte-for-byte reproducible across
                # CI checkouts and local builds.
                trace = json.loads(src.read_text(encoding="utf-8"))
                trace.pop("log", None)
                dst.write_text(json.dumps(trace, separators=(",", ":"), sort_keys=True) + "\n", encoding="utf-8")
            elif not dst.exists():
                os.symlink(src.resolve(), dst)
            args.append(str(Path(".lake/build/lib/lean") / rel))
        out = out_dir / (module + ".ltar")
        tasks.append((module, out, args))

    def run_task(task: tuple[str, Path, list[str]]) -> None:
        module, out, args = task
        proc = subprocess.run(
            [str(leantar), str(out), *args],
            cwd=stage,
            text=True,
            capture_output=True,
        )
        if proc.returncode != 0 or not out.is_file():
            fail(f"leantar failed for core module {module}:\n{proc.stdout[-1000:]}\n{proc.stderr[-1000:]}")
        ltars[module] = out

    workers = max(1, min(8, os.cpu_count() or 1))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        list(pool.map(run_task, tasks))
    print(f"    packed {len(ltars)} Lean/Lake core modules into .ltar files ({workers} workers)")
    return ltars


def read_import_graph(modules: dict[str, dict], dump_script: Path, lean_bin: Path, work_dir: Path) -> dict[str, list[str]]:
    tsv = work_dir / "module-list.tsv"
    missing_source: list[str] = []
    with tsv.open("w", encoding="utf-8") as handle:
        for module in sorted(modules):
            info = modules[module]
            source = info["source_root"] / (str(info["rel_base"]) + ".lean")
            if not source.is_file():
                missing_source.append(module)
                continue
            handle.write(f"{source}\t{module}\n")
    if missing_source:
        fail(f"{len(missing_source)} packed modules have no source file (e.g. {missing_source[:3]})")

    env = dict(os.environ)
    env["PATH"] = str(lean_bin.parent) + os.pathsep + env.get("PATH", "")
    proc = subprocess.run(
        [str(lean_bin), "--run", str(dump_script), str(tsv)],
        cwd=work_dir,
        env=env,
        text=True,
        capture_output=True,
    )
    if proc.returncode != 0:
        fail(f"Lean import dump failed:\n{proc.stdout[-2000:]}\n{proc.stderr[-2000:]}")
    deps: dict[str, list[str]] = {module: [] for module in modules}
    unknown: dict[str, list[str]] = {}
    for line in proc.stdout.splitlines():
        if "\t" not in line:
            continue
        module, raw = line.split("\t", 1)
        if module not in deps:
            continue
        found: list[str] = []
        for name in raw.split(","):
            if not name or name == module:
                continue
            if name in modules:
                found.append(name)
            elif name.split(".", 1)[0] not in CORE_ROOTS and not modules[module].get("core"):
                unknown.setdefault(module, []).append(name)
        deps[module] = sorted(set(found))
    if unknown:
        sample = next(iter(unknown.items()))
        fail(f"{len(unknown)} modules import non-core modules absent from the pack, e.g. {sample}")
    return deps


def lookup_ltars(modules: dict[str, dict], mathlib_dir: Path, lake_bin: Path, cache_dir: str | None, work_dir: Path) -> dict[str, Path]:
    env = dict(os.environ)
    if cache_dir:
        env["MATHLIB_CACHE_DIR"] = str(Path(cache_dir).resolve())
    names = sorted(modules)
    found: dict[str, Path] = {}
    line_re = re.compile(r"^([A-Za-z0-9_.]+):\s+(.+\.ltar)\s*$")
    for start in range(0, len(names), LOOKUP_BATCH):
        batch = names[start:start + LOOKUP_BATCH]
        proc = subprocess.run(
            [str(lake_bin), "exe", "cache", "lookup", *batch],
            cwd=mathlib_dir,
            env=env,
            text=True,
            capture_output=True,
        )
        if proc.returncode != 0:
            fail(f"cache lookup failed for modules {batch[0]}..{batch[-1]}:\n{proc.stderr[-3000:]}")
        for line in proc.stdout.splitlines():
            match = line_re.match(line)
            if match and match.group(1) in modules:
                found[match.group(1)] = Path(match.group(2))
        print(f"    looked up {min(start + len(batch), len(names))}/{len(names)} modules")
    missing = [name for name in names if name not in found]
    if missing:
        fail(f"cache lookup returned no .ltar for {len(missing)} modules, e.g. {missing[:5]}")
    return found


def prune_unreachable_core(modules: dict[str, dict], deps: dict[str, list[str]]) -> None:
    """Keep only Lean/Lake modules reachable from Mathlib/dependency imports (drop tool-only modules)."""
    core = {name for name, info in modules.items() if info.get("core")}
    if not core:
        return
    reachable: set[str] = set()
    queue: list[str] = []
    for name, info in modules.items():
        if info.get("core"):
            continue
        for dep in deps.get(name, []):
            if dep in core:
                queue.append(dep)
    while queue:
        name = queue.pop()
        if name in reachable:
            continue
        reachable.add(name)
        for dep in deps.get(name, []):
            if dep in core and dep not in reachable:
                queue.append(dep)
    removed = core - reachable
    for name in removed:
        modules.pop(name, None)
        deps.pop(name, None)
    for name in list(deps):
        deps[name] = [d for d in deps[name] if d in modules]
    print(f"    kept {len(reachable)} of {len(reachable) + len(removed)} Lean/Lake core modules reachable from Mathlib")


def build_sources_zip(modules: dict[str, dict], out_dir: Path, pack_id: str) -> dict:
    """Package the .lean sources for exactly the modules in the pack (deterministic, stored zip)."""
    name = f"{pack_id}-sources.zip"
    out = out_dir / name
    seen: set[str] = set()
    count = 0
    with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_STORED) as zf:
        for module in sorted(modules):
            info = modules[module]
            source = info["source_root"] / (str(info["rel_base"]) + ".lean")
            if not source.is_file():
                continue
            arcname = str(info["rel_base"]) + ".lean"
            if arcname in seen:
                fail(f"duplicate source archive path: {arcname}")
            seen.add(arcname)
            zi = zipfile.ZipInfo(arcname, date_time=(1980, 1, 1, 0, 0, 0))
            zi.compress_type = zipfile.ZIP_STORED
            zi.create_system = 3
            zi.external_attr = 0o100644 << 16
            zf.writestr(zi, source.read_bytes())
            count += 1
    return {"name": name, "bytes": out.stat().st_size, "sha256": sha256_file(out), "_files": count}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mathlib-dir", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--lean-bin", default=os.environ.get("LEAN_BIN", "lean"))
    parser.add_argument("--lake-bin", default="")
    parser.add_argument("--cache-dir", default=os.environ.get("MATHLIB_CACHE_DIR", ""))
    parser.add_argument("--core-lib-dir", default=os.environ.get("LEAN_CORE_LIB_DIR", ""))
    parser.add_argument("--core-src-dir", default=os.environ.get("LEAN_CORE_SRC_DIR", ""))
    parser.add_argument("--leantar", default=os.environ.get("LEANTAR_BIN", "leantar"))
    parser.add_argument("--chunk-mib", type=int, default=128)
    parser.add_argument("--pack-id", default=DEFAULT_PACK_ID)
    parser.add_argument("--base-url", default=DEFAULT_BASE_URL)
    parser.add_argument("--mathlib-tag", default=f"v{LEAN_VERSION}")
    parser.add_argument("--mathlib-commit", default="")
    args = parser.parse_args()

    mathlib_dir = args.mathlib_dir.resolve()
    out_dir = args.out.resolve()
    lean_bin = Path(args.lean_bin)
    if not lean_bin.is_file():
        found = shutil.which(args.lean_bin)
        if not found:
            fail(f"Lean executable not found: {args.lean_bin} (pass --lean-bin)")
        lean_bin = Path(found)
    lake_bin = Path(args.lake_bin) if args.lake_bin else lean_bin.with_name("lake")
    if not lake_bin.is_file():
        found = shutil.which(str(lake_bin))
        if not found:
            fail(f"lake executable not found next to {lean_bin}; pass --lake-bin")
        lake_bin = Path(found)
    if not mathlib_dir.is_dir():
        fail(f"Mathlib directory not found: {mathlib_dir}")

    dump_script = Path(__file__).with_name("dump-imports.lean")
    if not dump_script.is_file():
        fail(f"missing helper: {dump_script}")

    work_dir = out_dir.parent / (out_dir.name + ".work")
    if work_dir.exists():
        shutil.rmtree(work_dir)
    work_dir.mkdir(parents=True)
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True)

    print("==> Discovering Mathlib modules")
    modules = discover_modules(mathlib_dir)
    core_modules: dict[str, dict] = {}
    if args.core_lib_dir:
        core_lib_dir = Path(args.core_lib_dir).resolve()
        core_src_dir = Path(args.core_src_dir).resolve() if args.core_src_dir else core_lib_dir
        if not core_lib_dir.is_dir():
            fail(f"core library directory not found: {core_lib_dir}")
        core_modules = discover_core_modules(core_lib_dir, core_src_dir)
        modules.update(core_modules)
    print(f"    {len(modules)} modules ({len(core_modules)} Lean/Lake core), {sum(m['bytes'] for m in modules.values()) / 1024 / 1024:.1f} MiB extracted artifacts")
    print("==> Parsing imports with Lean")
    deps = read_import_graph(modules, dump_script, lean_bin, work_dir)
    prune_unreachable_core(modules, deps)
    if core_modules:
        core_modules = {name: info for name, info in core_modules.items() if name in modules}
    print(f"    {sum(len(v) for v in deps.values())} in-pack dependency edges")
    print("==> Locating Mathlib cache .ltar files")
    ltars: dict[str, Path] = {}
    mathlib_modules = {name: info for name, info in modules.items() if not info.get("core")}
    if mathlib_modules:
        ltars.update(lookup_ltars(mathlib_modules, mathlib_dir, lake_bin, args.cache_dir or None, work_dir))
    if core_modules:
        leantar = Path(args.leantar)
        if not leantar.is_file():
            found = shutil.which(args.leantar)
            if not found:
                fail(f"leantar executable not found: {args.leantar} (pass --leantar)")
            leantar = Path(found)
        ltars.update(pack_core_ltars(core_modules, core_lib_dir, leantar, work_dir))
    print(f"    {len(ltars)} .ltar files")

    chunk_limit = args.chunk_mib * 1024 * 1024
    chunks: list[dict] = []
    chunk_handle = None
    chunk_name = ""
    chunk_offset = 0
    chunk_index = 0
    manifest_modules: dict[str, dict] = {}
    total_source_bytes = 0
    done = 0

    def close_chunk() -> None:
        nonlocal chunk_handle, chunk_name, chunk_offset, chunk_index
        if chunk_handle is None:
            return
        chunk_handle.close()
        path = out_dir / chunk_name
        chunks.append({"name": chunk_name, "bytes": path.stat().st_size, "sha256": sha256_file(path)})
        print(f"    {chunk_name}: {path.stat().st_size / 1024 / 1024:.1f} MiB")
        chunk_handle = None
        chunk_name = ""
        chunk_offset = 0
        chunk_index = len(chunks)

    for module in sorted(modules):
        info = modules[module]
        ltar = ltars[module]
        data = ltar.read_bytes()
        if not data:
            fail(f"empty cache file for {module}: {ltar}")
        if chunk_handle is not None and chunk_offset + len(data) > chunk_limit:
            close_chunk()
        if chunk_handle is None:
            chunk_name = f"{args.pack_id}-{chunk_index:03d}.pack"
            chunk_handle = (out_dir / chunk_name).open("wb")
            chunk_offset = 0
        offset = chunk_offset
        chunk_handle.write(data)
        chunk_offset += len(data)
        total_source_bytes += len(data)
        manifest_modules[module] = {
            "deps": deps[module],
            "bytes": info["bytes"],
            "chunk": chunk_index,
            "offset": offset,
            "length": len(data),
            "root": info["root_hint"],
            "files": info["files"],
        }
        done += 1
        if done % 1000 == 0:
            print(f"    packed {done}/{len(modules)} modules")
        if chunk_offset >= chunk_limit:
            close_chunk()
    close_chunk()

    print("==> Building optional source archive")
    sources = build_sources_zip(modules, out_dir, args.pack_id)
    source_files = sources.pop("_files")
    print(f"    {sources['name']}: {source_files} .lean files, {sources['bytes'] / 1024 / 1024:.1f} MiB")

    manifest = {
        "format": "polars-lean4-mathlib-pack",
        "version": 1,
        "pack_id": args.pack_id,
        "lean_version": LEAN_VERSION,
        "lean_githash": LEAN_GITHASH,
        "mathlib_tag": args.mathlib_tag,
        "mathlib_commit": args.mathlib_commit,
        "base_url": args.base_url.rstrip("/") + "/",
        "chunk_mib": args.chunk_mib,
        "total_compressed_bytes": sum(c["bytes"] for c in chunks),
        "total_extracted_bytes": sum(m["bytes"] for m in manifest_modules.values()),
        "chunks": chunks,
        "modules": manifest_modules,
        "sources": sources,
    }
    manifest_path = out_dir / "manifest.json"
    with manifest_path.open("w", encoding="utf-8") as handle:
        json.dump(manifest, handle, separators=(",", ":"), sort_keys=True)
        handle.write("\n")
    meta = {key: manifest[key] for key in (
        "format", "version", "pack_id", "lean_version", "lean_githash", "mathlib_tag",
        "mathlib_commit", "base_url", "total_compressed_bytes", "total_extracted_bytes", "chunks", "sources",
    )}
    meta["format"] = "polars-lean4-mathlib-pack-meta"
    with (out_dir / "meta.json").open("w", encoding="utf-8") as handle:
        json.dump(meta, handle, separators=(",", ":"), sort_keys=True)
        handle.write("\n")
    license_path = mathlib_dir / "LICENSE"
    if license_path.is_file():
        shutil.copy2(license_path, out_dir / "LICENSE-Mathlib")
    print(
        f"Pack {args.pack_id}: {len(manifest_modules)} modules, {len(chunks)} chunk(s), "
        f"{manifest['total_compressed_bytes'] / 1024 / 1024:.1f} MiB compressed, "
        f"{manifest['total_extracted_bytes'] / 1024 / 1024:.1f} MiB extracted if all modules are materialized"
    )
    print(f"Manifest: {manifest_path}")


if __name__ == "__main__":
    main()
