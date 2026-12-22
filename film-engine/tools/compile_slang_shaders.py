#!/usr/bin/env python3
"""
Compiles all Modular Film Engine Slang shaders to BOTH:
  - Apple Metal (.metal -> .air -> standalone .metallib per entry point)
  - WebGPU (.wgsl, 100% core baseline requiredFeatures: [])
  - Vulkan (.spv, SPIR-V 1.3 for Vulkan 1.1 with only the Shader capability), with --spirv-out

Also validates at compile time that every shader obeys the FilmCompute canonical
binding order (buffers 0..B-1, textures 0..T-1, samplers 0..S-1 in Metal, and
contiguous @binding(0..B+T+S-1) in WGSL) with ZERO hand edits to generated code!
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
import re
import struct
import subprocess
import sys
from pathlib import Path


def parse_metal_bindings(metal_text: str, entry: str):
    # Find kernel / vertex / fragment signature for `entry` up to its opening `{`
    m = re.search(rf"\b{re.escape(entry)}\s*\((.*?)\)\s*\{{", metal_text, re.S)
    if not m:
        raise RuntimeError(f"Could not find entry `{entry}` in generated MSL")
    sig = m.group(1)
    bufs = sorted(int(x) for x in re.findall(r"\[\[buffer\((\d+)\)\]\]", sig))
    texs = sorted(int(x) for x in re.findall(r"\[\[texture\((\d+)\)\]\]", sig))
    smps = sorted(int(x) for x in re.findall(r"\[\[sampler\((\d+)\)\]\]", sig))
    return bufs, texs, smps


def parse_wgsl_bindings(wgsl_text: str):
    # Matches `@binding(N) @group(0) var...` (order of @binding/@group may vary)
    matches = re.findall(
        r"@(?:binding\((\d+)\)\s*@group\(\d+\)|group\(\d+\)\s*@binding\((\d+)\))\s+var(?:<([^>]+)>)?\s+\w+\s*:\s*([^;]+);",
        wgsl_text,
    )
    bufs, texs, smps = [], [], []
    for b1, b2, addr_space, ty in matches:
        idx = int(b1 if b1 else b2)
        ty_s = ty.strip()
        if addr_space:
            bufs.append(idx)
        elif ty_s.startswith("sampler"):
            smps.append(idx)
        else:
            texs.append(idx)
    return sorted(bufs), sorted(texs), sorted(smps)


def strip_wgsl_comments(stem: str, src: str) -> str:
    """Strict WGSL spec comment stripper supporting nested /* ... */ comments and all WGSL line breaks."""
    line_breaks = {"\n", "\r", "\v", "\f", "\u0085", "\u2028", "\u2029"}
    out = []
    i = 0
    n = len(src)
    depth = 0
    while i < n:
        ch = src[i]
        nxt = src[i + 1] if (i + 1) < n else ""
        if depth > 0:
            if ch == "/" and nxt == "*":
                depth += 1
                i += 2
            elif ch == "*" and nxt == "/":
                depth -= 1
                out.append(" ")
                i += 2
            else:
                i += 1
        else:
            if ch == "/" and nxt == "/":
                i += 2
                while i < n and src[i] not in line_breaks:
                    i += 1
                out.append("\n")
                if i < n:
                    i += 1
            elif ch == "/" and nxt == "*":
                depth = 1
                i += 2
            elif ch == "*" and nxt == "/":
                raise RuntimeError(f"[{stem}] Malformed WGSL: unexpected closing block comment `*/`")
            elif ch in line_breaks:
                out.append("\n")
                i += 1
            else:
                out.append(ch)
                i += 1
    if depth != 0:
        raise RuntimeError(f"[{stem}] Malformed WGSL: unclosed block comment `/*`")
    return "".join(out)


def verify_wgsl_core_baseline(stem: str, wgsl_path: Path):
    """Fail-closed WebGPU Core Baseline (`requiredFeatures: []`) validator on every compiled WGSL module."""
    wgsl_text = strip_wgsl_comments(stem, wgsl_path.read_text())
    if re.search(r"(?:^|[;\n])\s*enable\s+\w+", wgsl_text, re.M):
        raise RuntimeError(f"[{stem}] Violates WebGPU core baseline (`requiredFeatures: []`): non-core WGSL `enable` extension")

    # Strict allowlist of WebGPU Core Baseline (`requiredFeatures: []`) storage texture formats & access modes:
    core_storage_formats = {
        "rgba8unorm", "rgba8snorm", "rgba8uint", "rgba8sint",
        "rgba16uint", "rgba16sint", "rgba16float",
        "r32uint", "r32sint", "r32float",
        "rg32uint", "rg32sint", "rg32float",
        "rgba32uint", "rgba32sint", "rgba32float",
    }
    parsed_spans = set()
    for m in re.finditer(r"texture_storage_(?:1d|2d|2d_array|3d)\s*<\s*([A-Za-z0-9_]+)\s*,\s*([A-Za-z0-9_]+)\s*>", wgsl_text):
        parsed_spans.add(m.start())
        fmt, access = m.group(1), m.group(2)
        if fmt not in core_storage_formats:
            raise RuntimeError(
                f"[{stem}] Violates WebGPU core baseline (`requiredFeatures: []`): "
                f"storage texture format `{fmt}` is not in core baseline allowlist"
            )
        if access != "write":
            raise RuntimeError(
                f"[{stem}] Violates WebGPU core baseline (`requiredFeatures: []`): "
                f"storage texture access `{access}` (only `write` is core baseline)"
            )
    # Fail closed if any `texture_storage_` token did not parse cleanly above!
    for m in re.finditer(r"texture_storage_\w*", wgsl_text):
        if m.start() not in parsed_spans:
            raise RuntimeError(
                f"[{stem}] Violates WebGPU core baseline (`requiredFeatures: []`): "
                f"unparsed storage texture declaration `{m.group(0)}`"
            )


def verify_canonical_bindings(stem: str, entry: str, metal_path: Path, wgsl_path: Path):
    m_bufs, m_texs, m_smps = parse_metal_bindings(metal_path.read_text(), entry)
    w_bufs, w_texs, w_smps = parse_wgsl_bindings(wgsl_path.read_text())

    B, T, S = len(m_bufs), len(m_texs), len(m_smps)
    if m_bufs != list(range(B)) or m_texs != list(range(T)) or m_smps != list(range(S)):
        raise RuntimeError(
            f"[{stem}] Metal bindings not contiguous 0..N-1: "
            f"buffers={m_bufs}, textures={m_texs}, samplers={m_smps}"
        )

    expected_w_bufs = list(range(0, B))
    expected_w_texs = list(range(B, B + T))
    expected_w_smps = list(range(B + T, B + T + S))
    if w_bufs != expected_w_bufs or w_texs != expected_w_texs or w_smps != expected_w_smps:
        raise RuntimeError(
            f"[{stem}] WGSL bindings do not match canonical buffers->textures->samplers order!\n"
            f"  Expected: bufs={expected_w_bufs}, texs={expected_w_texs}, smps={expected_w_smps}\n"
            f"  Actual:   bufs={w_bufs}, texs={w_texs}, smps={w_smps}"
        )

    verify_wgsl_core_baseline(stem, wgsl_path)


def verify_metal_canonical_bindings(stem: str, entry: str, metal_path: Path):
    m_bufs, m_texs, m_smps = parse_metal_bindings(metal_path.read_text(), entry)
    if m_bufs != list(range(len(m_bufs))):
        raise RuntimeError(f"[{stem}] Metal buffer slots not canonical 0..B-1: {m_bufs}")
    if m_texs != list(range(len(m_texs))):
        raise RuntimeError(f"[{stem}] Metal texture slots not canonical 0..T-1: {m_texs}")
    if m_smps != list(range(len(m_smps))):
        raise RuntimeError(f"[{stem}] Metal sampler slots not canonical 0..S-1: {m_smps}")


def verify_spirv(stem: str, entry: str, path: Path):
    """Fail-closed check that a module runs on plain Vulkan 1.1 and keeps the canonical binding order.

    Bindings may skip a number (Slang drops a resource the shader never reads) but must stay in
    buffers -> textures -> samplers order, which is how the backend matches them to a BindGroup.
    """
    data = path.read_bytes()
    words = struct.unpack(f"<{len(data) // 4}I", data[: len(data) // 4 * 4])
    if len(words) < 5 or words[0] != 0x07230203:
        raise RuntimeError(f"[{stem}] Not a SPIR-V module")
    if words[1] > 0x00010300:
        raise RuntimeError(f"[{stem}] SPIR-V newer than 1.3 needs more than Vulkan 1.1")
    types, pointers, variables, binding_of, entries = {}, {}, [], {}, []
    i = 5
    while i < len(words):
        op, count = words[i] & 0xFFFF, words[i] >> 16
        if count == 0 or i + count > len(words):
            raise RuntimeError(f"[{stem}] Malformed SPIR-V")
        w = words[i : i + count]
        if op == 17 and w[1] != 1:  # OpCapability other than Shader
            raise RuntimeError(f"[{stem}] Needs SPIR-V capability {w[1]}, which not every Vulkan 1.1 device has")
        elif op == 15:  # OpEntryPoint
            raw = struct.pack(f"<{count - 3}I", *w[3:])
            entries.append(raw.split(b"\0", 1)[0].decode())
        elif op == 25:
            types[w[1]] = "texture"
            if w[7] == 1 and w[8] != 0:
                raise RuntimeError(f"[{stem}] A sampled texture names the format {w[8]}; it must match every texture bound to it")
        elif op == 26:
            types[w[1]] = "sampler"
        elif op == 32:
            pointers[w[1]] = (w[2], w[3])
        elif op == 59:
            variables.append((w[2], w[1]))
        elif op == 71 and w[2] == 33:
            binding_of[w[1]] = w[3]
        elif op == 71 and w[2] == 34 and w[3] != 0:
            raise RuntimeError(f"[{stem}] Uses descriptor set {w[3]}")
        i += count
    if entries != [entry]:
        raise RuntimeError(f"[{stem}] Expected the entry point `{entry}`, found {entries}")
    rank = {"buffer": 0, "texture": 1, "sampler": 2}
    order = []
    for var, ptr in variables:
        if var in binding_of:
            storage, pointee = pointers[ptr]
            order.append((binding_of[var], types.get(pointee, "?") if storage == 0 else "buffer"))
    order.sort()
    kinds = [kind for _, kind in order]
    if any(kind not in rank for kind in kinds) or [rank[k] for k in kinds] != sorted(rank[k] for k in kinds):
        raise RuntimeError(f"[{stem}] SPIR-V bindings not in buffers->textures->samplers order: {order}")
    if len({b for b, _ in order}) != len(order):
        raise RuntimeError(f"[{stem}] SPIR-V bindings collide: {order}")
    return order


def needs_rebuild(inputs, outputs):
    for o in outputs:
        if not o.exists():
            return True
    oldest_out = min(o.stat().st_mtime for o in outputs)
    newest_in = max(i.stat().st_mtime for i in inputs)
    return newest_in > oldest_out


def run_cmd(cmd):
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"Command failed ({res.returncode}): {' '.join(cmd)}\n{res.stdout}\n{res.stderr}")


def default_metal_target(sdk: str) -> str:
    if sdk == "iphoneos":
        return "air64-apple-ios18.0"
    if sdk == "iphonesimulator":
        return "air64-apple-ios18.0-simulator"
    if sdk == "macosx":
        return "air64-apple-macos14.0"
    return ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--slangc", required=True)
    ap.add_argument("--shader-dir", type=Path, required=True)
    ap.add_argument("--manifest", type=Path, required=True)
    ap.add_argument("--metal-out", type=Path, required=True)
    ap.add_argument("--wgsl-out", type=Path, required=True)
    ap.add_argument("--spirv-out", type=Path, help="also compile Vulkan SPIR-V modules into this folder")
    ap.add_argument("--metal-sdk", default="macosx", choices=["macosx", "iphoneos", "iphonesimulator"])
    ap.add_argument("--metal-target", default="")
    ap.add_argument("--no-metal", action="store_true")
    ap.add_argument("--skip-wgsl", action="store_true")
    ap.add_argument("--jobs", type=int, default=max(1, min(os.cpu_count() or 4, 8)))
    args = ap.parse_args()

    manifest = json.loads(args.manifest.read_text())
    if not args.no_metal:
        args.metal_out.mkdir(parents=True, exist_ok=True)
    if not args.skip_wgsl:
        args.wgsl_out.mkdir(parents=True, exist_ok=True)
    if args.spirv_out:
        args.spirv_out.mkdir(parents=True, exist_ok=True)

    metal_target = args.metal_target or default_metal_target(args.metal_sdk)
    target_stamp_path = args.metal_out / ".metal-target"
    force_metal_rebuild = False
    if not args.no_metal:
        prev_target = target_stamp_path.read_text().strip() if target_stamp_path.exists() else None
        if prev_target != metal_target:
            force_metal_rebuild = True
    script_path = Path(__file__).resolve()
    common_files = list((args.shader_dir / "common").glob("*.slang")) if (args.shader_dir / "common").exists() else []

    def process_item(item):
        src = args.shader_dir / item["file"]
        entry = item["entry"]
        stage = item["stage"]
        stem = item["stem"]
        # Optional preprocessor macros: one source file can build several variants (one stem each).
        defines = [f"-D{d}" for d in item.get("defines", [])]

        metal_src = args.metal_out / f"{stem}.metal"
        air_path = args.metal_out / f"{stem}.air"
        metallib_path = args.metal_out / f"{stem}.metallib"
        wgsl_path = args.wgsl_out / f"{stem}.wgsl"
        spirv_path = args.spirv_out / f"{stem}.spv" if args.spirv_out else None

        outs = []
        if not args.skip_wgsl:
            outs.append(wgsl_path)
        if not args.no_metal:
            outs.extend([metal_src, metallib_path])
        if spirv_path:
            outs.append(spirv_path)
        ins = [src, args.manifest, script_path] + common_files
        if not force_metal_rebuild and not needs_rebuild(ins, outs):
            if not args.no_metal and not args.skip_wgsl:
                verify_canonical_bindings(stem, entry, metal_src, wgsl_path)
            elif not args.skip_wgsl:
                verify_wgsl_core_baseline(stem, wgsl_path)
            elif not args.no_metal:
                verify_metal_canonical_bindings(stem, entry, metal_src)
            if spirv_path:
                verify_spirv(stem, entry, spirv_path)
            return False, None

        if spirv_path:
            run_cmd([
                args.slangc, str(src), "-I", str(args.shader_dir), *defines, "-DFILM_VULKAN",
                "-entry", entry, "-stage", stage, "-target", "spirv", "-profile", "spirv_1_3",
                # Without this a Texture2D<uint4> claims to be rgba32ui whatever is bound to it.
                "-default-image-format-unknown",
                "-fvk-use-entrypoint-name", "-o", str(spirv_path),
            ])
            spirv_path.touch()
            verify_spirv(stem, entry, spirv_path)

        if not args.skip_wgsl:
            run_cmd([
                args.slangc, str(src), "-I", str(args.shader_dir), *defines,
                "-entry", entry, "-stage", stage, "-target", "wgsl",
                "-o", str(wgsl_path),
            ])
            wgsl_path.touch()
            verify_wgsl_core_baseline(stem, wgsl_path)

        if not args.no_metal:
            run_cmd([
                args.slangc, str(src), "-I", str(args.shader_dir), *defines, "-DFILM_HALF",
                "-entry", entry, "-stage", stage, "-target", "metal",
                "-o", str(metal_src),
            ])
            metal_src.touch()
            if not args.skip_wgsl:
                verify_canonical_bindings(stem, entry, metal_src, wgsl_path)
            else:
                verify_metal_canonical_bindings(stem, entry, metal_src)
            metal_cmd = ["xcrun", "-sdk", args.metal_sdk, "metal", "-c"]
            if metal_target:
                metal_cmd.extend(["-target", metal_target])
            metal_cmd.extend([str(metal_src), "-o", str(air_path)])
            run_cmd(metal_cmd)
            run_cmd(["xcrun", "-sdk", args.metal_sdk, "metallib", str(air_path), "-o", str(metallib_path)])

        return True, f"[slang] Compiled & verified {stem} ({item['file']}::{entry}, {stage}, sdk={args.metal_sdk})"

    compiled_count = 0
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        for rebuilt, msg in pool.map(process_item, manifest["entries"]):
            if rebuilt:
                compiled_count += 1
                if msg:
                    print(msg)

    if not args.no_metal:
        target_stamp_path.write_text(metal_target + "\n")

    print(f"[slang] Done ({compiled_count} rebuilt, {len(manifest['entries'])} total entries).")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"[slang] ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
