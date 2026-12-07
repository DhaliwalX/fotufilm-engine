#!/usr/bin/env python3
"""Sync compiled Vogel WebGPU WGSL shaders and resolved web film catalog into web/public/vogel/."""
import argparse
import shutil
import subprocess
import sys
from pathlib import Path


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="Stage Vogel WebGPU runtime assets into web/public/vogel.")
    parser.add_argument(
        "--build-dir",
        type=Path,
        default=repo_root / "film-engine" / "build",
        help="Path to film-engine CMake build directory",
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
    exporter = args.build_dir / "export_web_catalog"

    for required, label in [
        (wgsl_src, "WGSL shaders directory"),
        (manifest_src, "Slang shader manifest"),
        (pack_src, "full_catalog.ffpack"),
        (exporter, "export_web_catalog binary"),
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
    for wf in wgsl_files:
        shutil.copy2(wf, wgsl_dst / wf.name)
    shutil.copy2(manifest_src, args.out_dir / "shaders" / "manifest.json")

    catalog_dst = args.out_dir / "catalog.json"
    subprocess.run([str(exporter), str(pack_src), str(catalog_dst)], check=True)
    size_kb = catalog_dst.stat().st_size / 1024.0
    print(f"[sync-web-vogel] Staged {len(wgsl_files)} WGSL shaders + catalog.json ({size_kb:.1f} KiB) -> {args.out_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
