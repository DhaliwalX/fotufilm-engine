#!/usr/bin/env python3
"""Sync single-source Vogel WebGPU runtime assets (WASM + full_catalog.ffpack + WGSL) into web/public/vogel/."""
import argparse
import json
import shutil
import sys
from pathlib import Path


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="Stage single-source Vogel WebGPU runtime assets into web/public/vogel.")
    parser.add_argument(
        "--build-dir",
        type=Path,
        default=repo_root / "film-engine" / "build",
        help="Path to host film-engine CMake build directory (WGSL shaders + full_catalog.ffpack)",
    )
    parser.add_argument(
        "--wasm-dir",
        type=Path,
        default=repo_root / "film-engine" / "build-wasm",
        help="Path to Emscripten film-engine build directory (vogel.mjs + vogel.wasm)",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=repo_root / "web" / "public" / "vogel",
        help="Destination directory under web/public",
    )
    args = parser.parse_args()

    wgsl_src = args.build_dir / "shaders" / "wgsl"
    manifest_src = repo_root / "film-engine" / "shaders" / "manifest.json"
    pack_src = args.build_dir / "assets" / "full_catalog.ffpack"
    if not pack_src.exists() and (args.wasm_dir / "assets" / "full_catalog.ffpack").exists():
        pack_src = args.wasm_dir / "assets" / "full_catalog.ffpack"
    prior_src = repo_root / "Sources" / "FotufilmCore" / "Resources" / "rec2020-reflectance-prior.coeff"
    wasm_mjs = args.wasm_dir / "vogel.mjs"
    wasm_bin = args.wasm_dir / "vogel.wasm"

    for required, label in [
        (wgsl_src, "WGSL shaders directory"),
        (manifest_src, "Slang shader manifest"),
        (pack_src, "full_catalog.ffpack"),
        (prior_src, "rec2020-reflectance-prior.coeff"),
        (wasm_mjs, "vogel.mjs Emscripten loader"),
        (wasm_bin, "vogel.wasm single-source Vogel binary"),
    ]:
        if not required.exists():
            print(f"error: missing {label}: {required}", file=sys.stderr)
            return 1

    wgsl_dst = args.out_dir / "shaders" / "wgsl"
    if args.out_dir.exists():
        shutil.rmtree(args.out_dir)
    wgsl_dst.mkdir(parents=True, exist_ok=True)

    wgsl_files = sorted(wgsl_src.glob("*.wgsl"))
    if not wgsl_files:
        print(f"error: no .wgsl files found in {wgsl_src}", file=sys.stderr)
        return 1
    wgsl_bundle = {}
    for wf in wgsl_files:
        shutil.copy2(wf, wgsl_dst / wf.name)
        wgsl_bundle[wf.stem] = wf.read_text(encoding="utf-8")
    shutil.copy2(manifest_src, args.out_dir / "shaders" / "manifest.json")
    (args.out_dir / "shaders" / "wgsl-bundle.json").write_text(
        json.dumps(wgsl_bundle, separators=(",", ":")),
        encoding="utf-8",
    )
    shutil.copy2(pack_src, args.out_dir / "full_catalog.ffpack")
    shutil.copy2(prior_src, args.out_dir / "rec2020-reflectance-prior.coeff")
    shutil.copy2(wasm_mjs, args.out_dir / "vogel.mjs")
    shutil.copy2(wasm_bin, args.out_dir / "vogel.wasm")

    pack_kb = pack_src.stat().st_size / 1024.0
    prior_kb = prior_src.stat().st_size / 1024.0
    wasm_kb = wasm_bin.stat().st_size / 1024.0
    print(
        f"[sync-web-vogel] Staged {len(wgsl_files)} WGSL shaders + vogel.wasm ({wasm_kb:.1f} KiB)"
        f" + full_catalog.ffpack ({pack_kb:.1f} KiB) + RPR1 prior ({prior_kb:.1f} KiB) -> {args.out_dir}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
