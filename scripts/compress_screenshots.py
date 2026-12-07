# /// script
# requires-python = ">=3.14"  # unparenthesized except (PEP 758)
# dependencies = ["pillow"]
# ///
"""Compress images added to ~/Downloads (where screenshots are saved) in place.

PNG files are capped at 2000px wide, quantized with pngquant and shrunk with
zopflipng; JPGs are re-saved with Pillow. Run from a Folder Action ('Folder Actions
Setup.app') on ~/Downloads whose Run Shell Script step passes input as arguments:
    ~/.local/bin/uv run --quiet ~/dev/dotfiles/scripts/compress_screenshots.py "$@"
Requires: brew install pngquant zopfli (uv installs pillow from the header above)
If the action never triggers, toggle "Enable Folder Actions" in that app.
"""

import os
import sys
import time
import traceback
from shutil import which
from subprocess import run

from PIL import Image

HOME = os.path.expanduser("~")
EXTS = (".png", ".jpg", ".jpeg")
MAX_WIDTH = 2000


def compress_png(file_path: str, tools: dict[str, str]) -> None:
    """Cap a PNG's width at MAX_WIDTH, quantize it to 32 colors and shrink it in place."""
    # Resize first: interpolation after quantizing would reintroduce thousands of colors.
    with Image.open(file_path) as img:
        if img.width > MAX_WIDTH:
            # thumbnail keeps the aspect ratio, PNG save keeps the ICC profile
            img.thumbnail((MAX_WIDTH, img.height), Image.Resampling.LANCZOS)
            img.save(file_path, dpi=img.info.get("dpi"))
    # check=False: pngquant exits 98/99 when the result would not be smaller
    run(
        [tools["pngquant"], "32", "--skip-if-larger", "--ext", ".png", "--force", file_path],
        capture_output=True,
        check=False,
    )
    run([tools["zopflipng"], "-y", file_path, file_path], capture_output=True, check=False)


os.environ["PATH"] += ":/opt/homebrew/bin"  # Folder Actions run with a minimal PATH
try:
    tools = {name: which(name) or "" for name in ("pngquant", "zopflipng")}
    if missing := [name for name, path in tools.items() if not path]:
        raise FileNotFoundError(f"Missing required binaries: {', '.join(missing)}")

    for file_path in sys.argv[1:]:
        stem, ext = os.path.splitext(file_path)
        if ext.lower() not in EXTS:
            continue
        if ext != ext.lower():  # normalize e.g. .PNG -> .png and .JPEG -> .jpg
            new_path = stem + (".jpg" if ext.lower() == ".jpeg" else ext.lower())
            os.replace(file_path, new_path)
            file_path = new_path  # noqa: PLW2901

        if file_path.endswith(".png"):
            compress_png(file_path, tools)
        else:
            Image.open(file_path).save(file_path, quality=75, optimize=True)

except OSError, ValueError:
    with open(f"{HOME}/Downloads/compress-screenshot.log", "a", encoding="utf-8") as log:
        log.write(f"{time.strftime('%H:%M:%S')}\n{sys.executable=}\n{os.environ['PATH']=}\n")
        log.write(f"{traceback.format_exc()}\n")
