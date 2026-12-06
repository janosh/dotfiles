"""Tests for the shared Typst prek hooks in .pre-commit-hooks.yaml."""

import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = f"{ROOT}/scripts/typst-compile.sh"

needs_typst = pytest.mark.skipif(not shutil.which("typst"), reason="needs the typst CLI")


@pytest.fixture
def repo(tmp_path: Path) -> Path:
    """Git repo with a shared helper in lib/ and a document in a subdirectory."""
    subprocess.run(["git", "init", "-q"], cwd=tmp_path, check=True)
    (tmp_path / "lib").mkdir()
    (tmp_path / "lib/helpers.typ").write_text("#let greet = [hi]\n")
    (tmp_path / "doc").mkdir()
    return tmp_path


def run_hook(repo: Path, *args: str) -> subprocess.CompletedProcess[str]:
    """Run the compile hook from the repo root like prek does."""
    return subprocess.run(
        [SCRIPT, *args], cwd=repo, capture_output=True, text=True, check=False
    )


@needs_typst
@pytest.mark.parametrize(
    ("sources", "args", "returncode"),
    [
        # parent-dir import needs the git toplevel as root, not the file's dir
        ({"doc/ok.typ": '#import "../lib/helpers.typ": greet\n#greet\n'}, [], 0),
        ({"doc/bad.typ": "#let x = \n"}, [], 1),
        # one broken file fails the run even when it comes first
        ({"doc/bad.typ": "#undefined\n", "doc/ok.typ": "= Fine\n"}, [], 1),
        # root-absolute import resolves against --root, else against the git toplevel
        ({"lib/abs.typ": '#import "/helpers.typ": greet\n#greet\n'}, ["--root", "lib"], 0),
        ({"doc/abs.typ": '#import "/helpers.typ": greet\n'}, [], 1),
    ],
)
def test_typst_compile(
    repo: Path, sources: dict[str, str], args: list[str], returncode: int
) -> None:
    """Pass compiling files, fail broken ones, and honor --root."""
    for rel_path, text in sources.items():
        (repo / rel_path).write_text(text)
    result = run_hook(repo, *args, *sources)
    assert result.returncode == returncode, result.stderr
    assert not result.stdout  # PDF bytes go to /dev/null, not the terminal


@pytest.mark.skipif(not shutil.which("curl"), reason="needs curl to fetch typstyle")
def test_typstyle_downloads_pinned_binary(tmp_path: Path) -> None:
    """Fetch the pinned release into an empty cache, verify it, and format in place."""
    typ_file = tmp_path / "doc.typ"
    typ_file.write_text("#let  x=1\n#x\n")
    env = {**os.environ, "XDG_CACHE_HOME": f"{tmp_path}/cache"}
    cmd = [f"{ROOT}/scripts/typstyle.sh", "-i", "--line-width", "100", str(typ_file)]
    for _ in range(2):  # second run reuses the cached binary
        subprocess.run(cmd, env=env, check=True, capture_output=True)
    assert typ_file.read_text() == "#let x = 1\n#x\n"
    cached = list((tmp_path / "cache/typstyle").glob("*/typstyle-*"))
    assert len(cached) == 1  # verified binary only, no leftover temp download
    version = subprocess.run(
        [cached[0], "--version"], capture_output=True, text=True, check=True
    ).stdout
    assert cached[0].parent.name in version


@needs_typst
def test_typst_compile_reports_every_failure(repo: Path) -> None:
    """Keep going after the first broken file so one run lists all errors."""
    for name in ("a", "b"):
        (repo / f"doc/{name}.typ").write_text("#undefined\n")
    result = run_hook(repo, "doc/a.typ", "doc/b.typ")
    assert result.returncode == 1
    assert "doc/a.typ" in result.stderr
    assert "doc/b.typ" in result.stderr
