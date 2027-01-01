#!/usr/bin/env python3
"""Starts a packaged Fotufilm and works in it through the app's own driver (lib/debug/driver.dart):
opens a photograph, develops it on two films, prints a scanned negative and exports each kind of
file, then looks at what came out. For the packages' check in CI, on Windows and Linux.

    flutter/tool/try-package.py <the app's program> <output folder>

Needs Pillow. Vogel is allowed onto a software Vulkan driver.
"""
import json
import os
import subprocess
import sys
import time
from pathlib import Path

from PIL import Image, ImageChops, ImageStat

ROOT = Path(__file__).resolve().parents[2]
PHOTO = ROOT / "docs/assets/readme/scan-kamo-fotufilm.jpg"
NEGATIVE = ROOT / "docs/assets/readme/scan-kamo-raw.jpg"
STARTS_WITH = {".jpg": b"\xff\xd8\xff", ".tif": (b"II", b"MM"), ".exr": b"\x76\x2f\x31\x01"}

app, out = sys.argv[1], Path(sys.argv[2]).resolve()
out.mkdir(parents=True, exist_ok=True)
commands, log = out / "commands", out / "log"
commands.write_text("")
log.write_text("")
environment = dict(os.environ, FOTUFILM_DRIVER_DIR=str(out), FILM_VULKAN_ALLOW_SOFTWARE="1")
output = open(out / "app.log", "w")
process = subprocess.Popen([app], env=environment, stdout=output, stderr=subprocess.STDOUT)


def lines():
    return log.read_text(errors="replace").splitlines()


def wait(what, done, seconds):
    end = time.monotonic() + seconds
    while not done():
        if process.poll() is not None:
            raise SystemExit(f"FAILED: the app ended ({process.returncode}) during: {what}")
        if time.monotonic() > end:
            raise SystemExit(f"FAILED: no answer in {seconds} s to: {what}")
        time.sleep(0.2)


def drive(*batch, seconds=600):
    for command in batch:
        text = json.dumps(command)
        seen = len(lines())
        clock = time.monotonic()
        with open(commands, "a") as file:
            file.write(text + "\n")
        answers = lambda: [l for l in lines()[seen:] if l.startswith(("ok ", "error "))]
        wait(text, answers, seconds)
        for line in lines()[seen:]:
            print(f"{time.monotonic() - clock:6.1f} s  {line}", flush=True)
        if answers()[0].startswith("error "):
            raise SystemExit("FAILED: " + text)


def export(name, kind):
    path = out / name
    drive({"export": [path.as_posix(), kind]}, {"waitExports": True})
    if not path.is_file() or path.stat().st_size < 10_000:
        raise SystemExit(f"FAILED: {name} was not exported")
    start = STARTS_WITH.get(path.suffix)
    if start and not path.read_bytes()[:4].startswith(start):
        raise SystemExit(f"FAILED: {name} is not a {path.suffix} file")
    return path


def picture(path):
    """The picture, small, once it is known to hold more than one flat tone."""
    image = Image.open(path).convert("RGB")
    image.thumbnail((400, 400))
    spread = ImageStat.Stat(image.convert("L")).stddev[0]
    print(f"          {path.name}: spread {spread:.1f}")
    if spread < 12:
        raise SystemExit(f"FAILED: {path.name} came out flat")
    return image


def colour(image):
    red, green, blue = image.split()
    return max(ImageStat.Stat(ImageChops.difference(a, b)).mean[0] for a, b in ((red, green), (green, blue)))


idle = {"wait": "idle"}
try:
    wait("starting", lambda: any(l.startswith("ready") for l in lines()), 300)
    time.sleep(3)
    drive({"open": [PHOTO.as_posix()]}, {"stock": "portra400"}, idle, {"snapshot": "photo"})
    portra = picture(export("portra400.png", "image/png"))
    for name, kind in ("portra400.jpg", "image/jpeg"), ("portra400.tif", "image/tiff"), ("portra400.exr", "image/x-exr"):
        export(name, kind)
    drive({"stock": "trix400"}, idle)
    trix = picture(export("trix400.png", "image/png"))
    if colour(portra) < 4 or colour(trix) > 6:
        raise SystemExit(f"FAILED: colour {colour(portra):.1f} on Portra 400, {colour(trix):.1f} on Tri-X 400")
    drive({"openNegative": [NEGATIVE.as_posix()]}, {"stock": "portra400"}, idle, {"snapshot": "negative"})
    negative = picture(export("negative.png", "image/png"))
    if colour(negative) < 4:
        raise SystemExit(f"FAILED: the negative printed without colour ({colour(negative):.1f})")
    print("The package works.")
finally:
    process.kill()
    process.wait()
    output.close()
    if sys.exc_info()[0]:
        print("---- app.log\n" + (out / "app.log").read_text(errors="replace")[-4000:])
