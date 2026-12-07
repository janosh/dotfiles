"""Tests for scripts/compress_screenshots.py."""

import os
import subprocess
import sys
from pathlib import Path

import pytest
from PIL import Image, ImageCms

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = f"{ROOT}/scripts/compress_screenshots.py"


@pytest.mark.parametrize(
    ("size", "expected_size"), [((3000, 1500), (2000, 1000)), ((1200, 600), (1200, 600))]
)
def test_png_width_capped_keeping_metadata(
    tmp_path: Path, size: tuple[int, int], expected_size: tuple[int, int]
) -> None:
    """Wide PNG files shrink keeping aspect, DPI and ICC; narrower ones stay untouched."""
    # no-op pngquant/zopflipng isolate the Pillow resize from their recompression
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    for tool in ("pngquant", "zopflipng"):
        (bin_dir / tool).write_text("#!/bin/sh\nexit 0\n")
        (bin_dir / tool).chmod(0o755)
    in_path = tmp_path / "Downloads/shot.PNG"
    in_path.parent.mkdir()
    icc_profile = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
    Image.new("RGBA", size, "teal").save(in_path, dpi=(144, 144), icc_profile=icc_profile)
    original_bytes = in_path.read_bytes()

    env = {**os.environ, "HOME": str(tmp_path), "PATH": f"{bin_dir}:{os.environ['PATH']}"}
    subprocess.run([sys.executable, SCRIPT, str(in_path)], env=env, check=True)

    assert not (tmp_path / "Downloads/compress-screenshot.log").is_file()
    out_path = tmp_path / "Downloads/shot.png"  # extension lowercased in place
    assert os.listdir(out_path.parent) == ["shot.png"]
    with Image.open(out_path) as img:
        assert img.size == expected_size
        assert img.info["icc_profile"] == icc_profile
        assert img.info["dpi"] == pytest.approx((144, 144), abs=0.01)
    if size == expected_size:  # not re-encoded when no resize is needed
        assert out_path.read_bytes() == original_bytes
