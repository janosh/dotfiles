"""Tests for the Seek file finder (apps/seek), driven through its CLI."""

import glob
import json
import os
import plistlib
import random
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unicodedata
from pathlib import Path

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

pytestmark = pytest.mark.skipif(
    sys.platform != "darwin" or not shutil.which("swiftc"), reason="Seek needs macOS + swiftc"
)

FIND, PACKAGE = (
    "/Users/me/dev/toolkits/apps/find/Find.swift",
    "/Users/me/dev/other/Package.swift",
)
WIKI, WIKI_JSON = "/Users/me/dev/wiki/", "/Users/me/dev/wiki/package.json"
BANNER = "/Users/me/dev/wiki/src/assets/pages/wiki-banner.svg"
EXAMPLES = "/Users/me/Documents/Misc/2026 - Test - Examples.pdf"
OLD, PLAN = "/Users/me/Documents/notes/examples-old.txt", "/Users/me/Documents/Über/plan.txt"
LAUNCHER, LAUNCHER_CONFIG = "/Applications/1Launcher.app/", "/Users/me/.config/1Launcher/"
INDEX_PATHS = [
    *(LAUNCHER, LAUNCHER_CONFIG, "/Users/me/Library/Application Support/1Launcher/"),
    *(FIND, PACKAGE, BANNER, EXAMPLES, OLD, WIKI, WIKI_JSON, PLAN),
]


@pytest.fixture(scope="module")
def seek(tmp_path_factory: pytest.TempPathFactory) -> tuple[str, str]:
    """Compile the Seek CLI once and write a small index file."""
    tmp_dir = tmp_path_factory.mktemp("seek")
    contents = tmp_dir / "Seek.app" / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    (contents / "Resources").mkdir()
    binary = f"{contents}/MacOS/Seek"
    command = ["swiftc", "-O", "-wmo", "-swift-version", "5", "-DSEEK_TESTS", "-o", binary]
    sources = [*glob.glob(f"{ROOT}/apps/seek/src/*.swift"), f"{ROOT}/tests/seek_ui.swift"]
    subprocess.run([*command, *sources], check=True)
    shutil.copy(f"{ROOT}/apps/seek/Info.plist", contents)
    shutil.copy(f"{ROOT}/apps/seek/index.sh", contents / "Resources")
    return binary, write_index(tmp_dir, INDEX_PATHS)


def run(
    seek: tuple[str, str], *args: str, env: dict[str, str] | None = None, check: bool = False
) -> subprocess.CompletedProcess[str]:
    """Run the Seek binary with args and return the finished process."""
    return subprocess.run(
        [seek[0], *args], check=check, capture_output=True, text=True, env=env
    )


def query(seek: tuple[str, str], text: str, *flags: str, index_path: str = "") -> list[str]:
    """Run one CLI query and return the result paths."""
    # a --limit in flags comes first, and the first one wins
    args = ("--query", text, "--index", index_path or seek[1], *flags, "--limit", "5")
    return run(seek, *args, check=True).stdout.splitlines()


def write_index(tmp_path: Path, paths: list[str]) -> str:
    """Write paths as an index file and return its path."""
    index_path = f"{tmp_path}/paths.txt"
    with open(index_path, "w") as file:
        file.write("\n".join(paths) + "\n")
    return index_path


def test_authentication(tmp_path: Path) -> None:
    """Run Swift auth checks with public OTP vectors and disposable certificates."""
    executable = f"{tmp_path}/auth-tests"
    sources = (
        "Authenticator",
        "Brave",
        "SSHClient",
        "SeekConfig",
        "SSHCertificate",
        "SSHAskpass",
        "SSHProfile",
    )
    subprocess.run(
        [
            "swiftc",
            "-swift-version",
            "5",
            "-parse-as-library",
            *(f"{ROOT}/apps/seek/src/{name}.swift" for name in sources),
            f"{ROOT}/tests/seek_auth.swift",
            "-o",
            executable,
        ],
        check=True,
    )
    subprocess.run([executable, str(tmp_path)], check=True, timeout=30)


@pytest.mark.parametrize(
    "arguments",
    [
        ("ssh", "../unknown"),
        ("ssh", "renew", "invalid alias"),
        ("ssh", "verify", "-other"),
        ("ssh", "allow", "unknown"),
        ("ssh", "missing", "--help"),
        ("otp", "fill", "01", "login.example.org"),
        ("otp", "fill", "1", "example.org:8080"),
        ("otp", "fill", "1", "login.example.org", "--calc", "2+2"),
        ("otp", "show", "1"),
    ],
)
def test_auth_cli_rejects_bad_requests(
    seek: tuple[str, str], arguments: tuple[str, ...], tmp_path: Path
) -> None:
    """Invalid auth requests cannot reach 1Password or another CLI handler."""
    env = {**os.environ, "CFFIXED_USER_HOME": str(tmp_path)}
    run(seek, "--init-config", env=env, check=True)
    result = run(seek, *arguments, env=env)
    assert result.returncode == 2
    assert not result.stdout
    assert "seek ssh status" in result.stderr


def test_ssh_profiles(seek: tuple[str, str], tmp_path: Path) -> None:
    """Read live private configuration through the CLI symlink, including after replacement."""
    cli = tmp_path / "seek"
    cli.symlink_to(seek[0])
    custom = str(cli), seek[1]
    env = {**os.environ, "CFFIXED_USER_HOME": str(tmp_path)}
    run(custom, "--init-config", env=env, check=True)
    path = tmp_path / ".config" / "seek" / "config.json"
    assert path.stat().st_mode & 0o777 == 0o600
    initial = json.loads(path.read_text())
    assert initial["ssh"] == []
    assert run(custom, "ssh", "status", "--json", env=env, check=True).stdout == "{}\n"
    profile = {
        "name": "new-lab",
        "login": "Vault login",
        "issuer": "Research",
        "domain": "example.org",
        "access": {"master": {"port": 22, "hosts": ["gpu-1"]}},
    }
    path.write_text(json.dumps({**initial, "ssh": [profile]}))
    run(custom, "--init-config", env=env, check=True)
    help_text = run(custom, "ssh", "--help", env=env, check=True).stdout
    assert "new-lab (SSH masters) — gpu-1" in help_text
    assert "Vault login" not in help_text
    assert "[unattended]" not in help_text
    stored = path.parent / "auth" / "login-new-lab.enc"
    stored.parent.mkdir(exist_ok=True)
    stored.write_text("sealed")
    assert "gpu-1 [unattended]" in run(custom, "ssh", "--help", env=env, check=True).stdout
    run(custom, "ssh", "forget", "new-lab", env=env, check=True)
    assert not stored.exists()
    for args in [("renew", "new-lab"), ("verify", "gpu-1"), ("allow", "gpu-1"), ("unknown",)]:
        assert run(custom, "ssh", *args, env=env).returncode == 2
    changed = tmp_path / "changed"
    changed.write_text(json.dumps({**initial, "ssh": [profile, profile]}))
    changed.chmod(0o600)
    changed.replace(path)
    assert "conflicting SSH profile" in run(custom, "ssh", "--help", env=env).stderr
    path.write_text("invalid")
    assert run(custom, "ssh", "status", "--json", env=env).returncode == 1
    assert "seek otp list" in run(custom, "otp", "--help", env=env, check=True).stdout
    assert run(custom, "--init-config", env=env).returncode != 0
    assert path.read_text() == "invalid"


def test_ssh_askpass(seek: tuple[str, str]) -> None:
    """Round-trip a dummy OpenSSH prompt over a private socket without a terminal."""
    prompt = "user@fixture.invalid's password: "
    answer = b" dummy password "
    parent, child = socket.socketpair()
    with (
        parent,
        child,
        subprocess.Popen(
            [seek[0], prompt],
            stdin=child.fileno(),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env={"SEEK_SSH_ASKPASS": "1"},
        ) as process,
    ):
        parent.settimeout(5)
        parent.sendall(len(answer).to_bytes(2) + answer)
        assert process.communicate(timeout=5) == (answer, b"")
        assert process.returncode == 0
        assert parent.recv(2 + len(prompt)) == len(prompt).to_bytes(2) + prompt.encode()


def nfd(text: str) -> str:
    """Decompose text to NFD, as HFS+ and some tools store names."""
    return unicodedata.normalize("NFD", text)


@pytest.mark.parametrize(
    ("text", "expected_first"),
    [
        ("find.swift", FIND),
        ("1launcher", LAUNCHER),  # apps beat hidden/Library config
        ("wiki banner", BANNER),
        ("TEST EXAMPLES", EXAMPLES),
        ("wiki", WIKI),  # exact name beats deeper matches
        ("wibnr", BANNER),  # fuzzy subsequence
        ("wiki\tbanner\n", BANNER),  # pasted
    ],
)
def test_top_result(seek: tuple[str, str], text: str, expected_first: str) -> None:
    """Best match for a query comes first."""
    assert query(seek, text)[0] == expected_first


def test_recency_tiers(seek: tuple[str, str], tmp_path: Path) -> None:
    """Newer beats older across the 1/7/30-day tiers, except in Library, hidden or future."""
    days_old = {"aa": 0.5, "bb": 3, "cc": 15, "dd": 60, "ee": -9, "Library": 0, ".h": 0}
    paths = {name: f"{tmp_path}/{name}/report.txt" for name in days_old}
    now = time.time()
    for name, path in paths.items():
        os.makedirs(os.path.dirname(path))
        open(path, "w").close()
        mtime = now - days_old[name] * 86400
        os.utime(path, (mtime, mtime))
    index_path = f"{tmp_path}/paths.txt"
    # reverse order so index-order tie breaks can't help; no trailing newline: last path counts
    with open(index_path, "w") as file:
        file.write("\n".join(reversed(paths.values())))
    # reversed() put ee before dd, which tie
    expected = [paths[name] for name in ("aa", "bb", "cc", "ee", "dd", "Library", ".h")]
    assert query(seek, "report", "--limit", "7", index_path=index_path) == expected
    # recency also lifts hits that their names alone rank below the limit
    for name in ("ee", "dd"):
        assert query(
            seek,
            "report",
            "--limit",
            "1",
            index_path=write_index(tmp_path, [paths[name], paths["aa"]]),
        ) == [paths["aa"]]


def test_recency_in_broad_searches(seek: tuple[str, str], tmp_path: Path) -> None:
    """A new file and a new project folder beat 5000 paths that rank higher without dates."""
    new_file = f"{tmp_path}/report"
    # 400 characters deeper: only the recency and project points together make up for that
    project = f"{tmp_path}/{'x' * 200}/{'y' * 200}/report/"
    os.makedirs(f"{project}.git")
    open(new_file, "w").close()
    others = [f"/n/{idx}/report" for idx in range(5000)]
    for path in (new_file, project):
        index_path = write_index(tmp_path, [*others, path])
        assert query(seek, "report", "--limit", "1", index_path=index_path) == [path]


def write_usage(tmp_path: Path, usage: dict[str, tuple[int, float]]) -> str:
    """Write a usage store mapping path -> (open count, days since last open)."""
    usage_path = f"{tmp_path}/usage.json"
    now = time.time()
    with open(usage_path, "w") as file:
        json.dump(
            {
                path: {"count": count, "last": now - days * 86400}
                for path, (count, days) in usage.items()
            },
            file,
        )
    return usage_path


@pytest.mark.parametrize(
    ("text", "count", "days", "expected_first"),
    [
        ("report", 3, 0, "q3-report.txt"),  # 3 fresh opens (+40) beat a name-start match (+30)
        ("report", 1, 0, "report.txt"),  # one open (+20) does not
        ("report", 10, 90, "report.txt"),  # heavy but long-ago use has decayed
        ("rpt", 50, 0, "rpt.txt"),  # no amount of use beats a contiguous file-name match
    ],
)
def test_frecency(
    seek: tuple[str, str],
    tmp_path: Path,
    text: str,
    count: int,
    days: float,
    expected_first: str,
) -> None:
    """Often and recently opened paths beat slightly better matches, not much better ones."""
    paths = {
        name: f"{tmp_path}/x/{name}" for name in ("report.txt", "q3-report.txt", "rpt.txt")
    }
    os.makedirs(f"{tmp_path}/x")
    for path in paths.values():
        open(path, "w").close()
    index_path = write_index(tmp_path, list(paths.values()))
    usage_path = write_usage(tmp_path, {paths["q3-report.txt"]: (count, days)})
    found = query(seek, text, "--usage", usage_path, index_path=index_path)
    assert found[0] == paths[expected_first]
    prefixes = [text[:end] for end in range(len(text) + 1)]
    assert query_sequence(seek, prefixes, index_path, "--usage", usage_path)[-1] == (
        text,
        found,
    )


def test_recent_on_empty_query(seek: tuple[str, str], tmp_path: Path) -> None:
    """Empty query lists up to 10 existing, indexed opened paths, latest first."""
    paths = [f"{tmp_path}/file{idx}.txt" for idx in range(12)]
    for path in paths:
        open(path, "w").close()
    unindexed = f"{tmp_path}/unindexed.txt"
    open(unindexed, "w").close()
    index_path = write_index(tmp_path, [*paths, f"{tmp_path}/deleted.txt"])
    # file0 opened last
    usage: dict[str, tuple[int, float]] = {path: (1, idx) for idx, path in enumerate(paths)}
    usage |= {f"{tmp_path}/deleted.txt": (5, 0), unindexed: (5, 0)}
    usage_path = write_usage(tmp_path, usage)
    assert (
        query(seek, "", "--usage", usage_path, "--limit", "20", index_path=index_path)
        == paths[:10]
    )
    assert query(seek, "", "--usage", usage_path, index_path=index_path) == paths[:5]


@pytest.mark.parametrize(
    ("text", "expected_first"),
    [
        ("saf", "/Applications/Safari.app/"),
        ("term", "/System/Applications/Utilities/Terminal.app/"),
        ("wid", f"{os.path.expanduser('~')}/Applications/Widget.app/"),
    ],
)
def test_installed_apps_first(
    seek: tuple[str, str], tmp_path: Path, text: str, expected_first: str
) -> None:
    """Installed apps beat exact-name folders and shorter stray .app copies."""
    competitors = [
        *("/Users/me/saf/", "/opt/Safari.app/", "/Users/me/term/", "/x/Terminal.app/"),
        *("/Users/me/wid/", "/o/Widget.app/", "/Users/me/Applications/Old/Widget.app/"),
    ]
    index_path = write_index(tmp_path, [*competitors, expected_first])
    assert query(seek, text, index_path=index_path)[0] == expected_first


@pytest.fixture(scope="module")
def big_index(tmp_path_factory: pytest.TempPathFactory) -> str:
    """30k random paths: enough for several parallel chunks and full top-K heaps."""
    rng = random.Random(0)
    words = ["src", "lib", "test", "data", "report", "seek", "notes", "alpha", "beta", "x"]
    path = f"{tmp_path_factory.mktemp('big')}/paths.txt"
    with open(path, "w") as file:
        for idx in range(30_000):
            parts = rng.choices(words, k=rng.randint(1, 5))
            ext = rng.choice(["py", "md", "txt"])
            file.write(f"/n/{'/'.join(parts)}/{rng.choice(words)}{idx}.{ext}\n")
    return path


def test_index_file(seek: tuple[str, str], big_index: str, tmp_path: Path) -> None:
    """A built index finds opened paths like the text does; other builds' and cut ones fail."""
    built, broken = f"{tmp_path}/index.bin", f"{tmp_path}/broken.bin"
    with open(big_index) as file:
        others = file.read().splitlines()
    opened = ["/usr/bin/true", "/usr/bin/env", "/usr/bin/false"]  # exist, as opened paths must
    text_index = write_index(tmp_path, [*opened[:2], *others, opened[2]])
    run(seek, "--build-index", text_index, built, check=True)
    usage = write_usage(tmp_path, {path: (1, days) for days, path in enumerate(opened)})
    assert query(seek, "", "--usage", usage, index_path=built) == opened
    for text in ("", "x12", "src rep"):
        args = (seek, text, "--usage", usage, "--limit", "50")
        assert query(*args, index_path=built) == query(*args, index_path=text_index) != []
    with open(built, "rb") as file:
        content = file.read()
    stamp = bytes(byte ^ 1 for byte in content[8:16])
    for case in (
        content[:8] + stamp + content[16:],
        content[: len(content) // 2],
        content[:9],
    ):
        with open(broken, "wb") as file:
            file.write(case)
        result = run(seek, "--query", "x", "--index", broken)
        assert (result.returncode, "cannot read index" in result.stderr) == (1, True)


@pytest.mark.parametrize("text", ["a", "se", "rep no", "xa", "t1", "se .txt", "in:alpha/beta"])
def test_top_k_matches_full_ranking(seek: tuple[str, str], big_index: str, text: str) -> None:
    """Per-chunk top-K heaps plus merge give the same top 5 as ranking every match."""
    top5 = query(seek, text, index_path=big_index)
    assert len(top5) == 5
    assert top5 == query(seek, text, "--limit", "100000", index_path=big_index)[:5]


@pytest.mark.parametrize(
    ("args", "status", "message"),
    [
        *[
            (f"--query a --limit {limit}", 2, "--limit must be")
            for limit in ("0", "-1", "abc")
        ],
        *[
            (f"find {bad}", 2, "usage: seek find")
            for bad in ("", "?", "--limit 0 a", "--jsn a")
        ],
        ("find a", 1, "the app is not running"),
        ("--query", 2, "usage: --query"),
        ("--query a --index /missing", 1, "cannot read index /missing"),
        ("--query a --usage /missing", 1, "cannot read usage /missing"),
        ("--build-index only-one", 2, "--build-index needs"),
        ("--build-index /missing /missing/out", 1, "cannot build /missing/out"),
        ("--contact ada --contacts /missing", 1, "cannot read contacts"),
        ("--watch --event unknown /x", 2, "unknown --event"),
        ("--watch --index /missing /x", 2, "cannot read index /missing"),
    ],
)
def test_rejects_bad_flags(
    seek: tuple[str, str], tmp_path: Path, args: str, status: int, message: str
) -> None:
    """Bad flags and unreadable files fail with a message instead of crashing."""
    home = {"CFFIXED_USER_HOME": str(tmp_path)}  # away from the real index and usage
    result = run(seek, *args.split(), env={**os.environ, **home})
    assert (result.returncode, result.stdout) == (status, "")
    assert message in result.stderr


def test_ui_check_help_and_tab(seek: tuple[str, str]) -> None:
    """Help fits; the best match is on top; Tab moves between folders; Settings stores."""
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="seekui") as home:
        result = run(seek, "--ui-check", env={**os.environ, "CFFIXED_USER_HOME": home})
    # Tab on ~/b c with '.pdf b -old -"x y' typed keeps the filters (closing the quote), not
    # the word that found it
    queries = ["in:~/b\\ c/", "in:~/", f"in:{os.path.dirname(home)}/", "in:/", "in:/"]
    expected = "help fits\n"
    # the selected row (*) is always the top one: the answer only if it outranks files
    for text, rows, arrows in (
        ("", "x.txt*, b c", "1 1 1 1 1 1 1"),
        ("2+3", "= 5*, x.txt, b c", "1 1 1 1 answer answer answer"),
        ("act", "x.txt*, Actions, b c", "answer 1 1 answer 1 1 1"),
        ("actions", "Actions*, x.txt, b c", "1 1 1 1 answer answer answer"),
    ):
        expected += f"rows for '{text}': {rows}\narrows: {arrows}\n"
    expected += "".join(f'{query} .pdf -old -"x y" \n' for query in queries)
    # ⌘⌫ and ⌘⇧⌫ stay out of the menu (it ignores Shift on Backspace); only ⌘⇧⌫ clears recents
    expected += "menu takes it: false clears: false\nmenu takes it: false clears: true\n"
    expected += "panel actions while hidden: false\n"
    expected += "deferred hidden search: true\n"
    refused = "A shortcut needs ⌘, ⌃ or ⌥."
    expected += (
        f"{refused} Type a shortcut… ⌘Space 256\n"  # plain K: still recording, ⌘Space kept
    )
    expected += " ⌃⇧K ⌃⇧K 4608\n"
    expected += f"{home}/Movies|*.photoslibrary\n"  # trimmed, ~ expanded, blank lines dropped
    expected += (
        "~/Movies/|*.photoslibrary|~/Pictures|/data\n"  # picked folders appended, ~ for home
    )
    expected += "reindex queued: true\n"
    # the Rescan button rests during a scan and asks for one when clicked
    expected += "Scanning… false\n2 paths true\nrescan queued: true\n"
    # macOS logs this when a process reads file URLs back that it put on a pasteboard itself
    noise = "sandbox_extension_consume failed: 1 (Operation not permitted)\n"
    stderr = result.stderr.replace(noise, "")
    assert (result.returncode, result.stdout, stderr) == (0, expected, "")


@pytest.fixture(scope="module")
def unicode_index(tmp_path_factory: pytest.TempPathFactory) -> str:
    """Accented names in NFC and NFD (as HFS+ and many apps store them on APFS)."""
    paths = [
        "/u/Ärger.txt",
        nfd("/u/Übersicht.pdf"),
        "/u/ÉCOLE/plan.txt",
        nfd("/u/Résumé.pdf"),
        "/u/Uber.txt",
    ]
    # NFC, NFD, then an NFC copy as long as the NFD one: any NFD score loss puts it last
    paths += [
        "/b/Bär.md",
        nfd("/b/Bär.md"),
        "/bb/Bär.md",
        "/c/Café",
        nfd("/c/Café"),
        "/cc/Café",
    ]
    paths += [nfd("/k/한국.txt")]
    return write_index(tmp_path_factory.mktemp("unicode"), paths)


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("ärger", ["/u/[Ärger].txt"]),
        ("ÄRGER", ["/u/[Ärger].txt"]),
        ("äg", ["/u/[Ä]r[g]er.txt"]),
        ("übersicht", [nfd("/u/[Übersicht].pdf")]),  # NFC query, NFD path
        (nfd("ÜBERSICHT"), [nfd("/u/[Übersicht].pdf")]),  # NFD query
        ("üsi", [nfd("/u/[Ü]ber[si]cht.pdf")]),  # highlight covers the whole NFD letter
        ("école", ["/u/[ÉCOLE]/plan.txt"]),
        ("RÉSUMÉ", [nfd("/u/[Résumé].pdf")]),
        (
            "uber",
            ["/u/[Uber].txt", nfd("/[u]/Ü[ber]sicht.pdf")],
        ),  # accents stay distinct: u skips Ü
        ("bär", ["/b/[Bär].md", nfd("/b/[Bär].md"), "/bb/[Bär].md"]),  # NFD scores like NFC
        ("CAFÉ", ["/c/[Café]", nfd("/c/[Café]"), "/cc/[Café]"]),  # exact name ending in NFD é
        ("한", [nfd("/k/[한]국.txt")]),  # NFD Hangul syllable: 2 jamo, highlighted whole
    ],
)
def test_unicode_case_and_normalization(
    seek: tuple[str, str], unicode_index: str, text: str, expected: list[str]
) -> None:
    """Non-ASCII letters match case- and NFC/NFD-insensitively, with correct highlights."""
    assert query(seek, text, "--highlight", index_path=unicode_index) == expected


def query_sequence(
    seek: tuple[str, str], texts: list[str], index_path: str, *flags: str
) -> list[tuple[str, list[str]]]:
    """Run texts in turn through the narrowing cache; (text, results) per query."""
    lines = query(seek, "\n".join(texts), "--queries", *flags, index_path=index_path)
    blocks: list[list[str]] = []
    for line in lines:
        if line.startswith("# "):
            blocks.append([])
        else:
            blocks[-1].append(line)
    assert len(blocks) == len(texts)
    return list(zip(texts, blocks, strict=True))


@pytest.fixture(scope="module")
def aged_index(seek: tuple[str, str], tmp_path_factory: pytest.TempPathFactory) -> str:
    """Files new (5 h), week (5 d), big (30 d, 1200 bytes) and a 1-day-old folder in t/."""
    tmp_path = tmp_path_factory.mktemp("aged")
    now = time.time()
    for name, days in {"new": 0.2, "dir": 1, "week": 5, "big": 30}.items():
        path = f"{tmp_path}/t/{name}"
        if name == "dir":
            os.makedirs(path)
        else:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as file:
                file.write("x" * (1200 if name == "big" else 10))
        os.utime(path, (now - days * 86400, now - days * 86400))
    # folders end in / as fd writes them
    names = ("new", "dir/", "week", "big")
    index_path = write_index(tmp_path, [f"{tmp_path}/t/{name}" for name in names])
    run(seek, "--build-index", index_path, f"{index_path}.bin", check=True)
    return index_path


@pytest.mark.parametrize(
    ("index_name", "texts"),  # queries separated by "|"
    [
        ("big", "r|re|rep|re|rep no|rep n|rep|r||se|SE|se1|s|se12"),
        ("big", "t1|t1 a|t1|t12|t1 a x|a x|x"),
        ("unicode", f"b|bä|b|bär|BÄR|{nfd('bär')}|ü|üb|u|ub"),
        *[  # every keystroke of a typed query
            ("small", "|".join(text[:end] for end in range(len(text) + 1)))
            for text in (
                *("wiki banner", "find.swift", "1Launcher", "texmp", "wiki  b"),
                *("zzz", ".pdf", "wiki .json", "in:dev/wiki b", "in:/Users/me/dev/wiki p"),
                *("wiki -banner -.json", "kind:code -in:other", "-kind:doc c"),
                *('"2026 - test" e', 'wiki -"wiki-" p'),
            )
        ],
        # filters tightening (narrows) and loosening (rescans)
        (
            "small",
            "in:dev|in:dev/wiki|in:dev|in:dev/wiki|in:dev/wiki .json|in:dev/wiki .json .svg",
        ),
        ("small", "in:/Users/me/dev/wiki|in:/Users/me/dev|in:dev .svg|.svg"),
        ("small", "wiki -banner|wiki|wiki -kind:code|wiki -kind:code -in:pages|wiki"),
        # fuzzy pan finds plan.txt, which has no "pa": rescans
        ("small", 'wiki|"wiki-"|"wiki"|"wiki-"|wiki|"test" examples|examples|"pa"|pan'),
        ("small", "dir:|dir: wiki|wiki|file: wiki|dir: wiki"),
        ("aged", "mod:1w|mod:1w <1k|mod:2d <1k|mod:2d|mod:1w|>1b|>1kb|>1b|<1k|<5b|<1k"),
        ("aged", "dir:|dir: mod:2d|mod:2d|mod:12h"),
        ("aged", "mod:1y|mod:1y -week|mod:1y -week -.x|mod:1y"),  # dropping excludes
    ],
)
def test_narrowing_matches_fresh_search(
    seek: tuple[str, str],
    big_index: str,
    unicode_index: str,
    aged_index: str,
    index_name: str,
    texts: str,
) -> None:
    """Typing, backspacing and retyping through narrowing equals fresh searches."""
    index_path = {"big": big_index, "unicode": unicode_index, "aged": aged_index}.get(
        index_name, seek[1]
    )
    typed = texts.split("|")
    fresh = query_sequence(seek, typed, index_path, "--limit", "10", "--fresh")
    assert query_sequence(seek, typed, index_path, "--limit", "10") == fresh
    # --fresh searches like a lone query (here the one after the most narrowing)
    assert fresh[-1][1] == query(seek, typed[-1], "--limit", "10", index_path=index_path)


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("3*1.2", "3.6"),  # binary round-off hidden by 12 significant digits
        ("0.1 + 0.2", "0.3"),
        ("(2+3)^2/7", "3.57142857143"),
        ("2**10", "1024"),
        ("2^3^2", "512"),  # right-associative
        ("-2^2", "-4"),  # power binds tighter than unary minus
        ("sqrt(2)", "1.41421356237"),
        ("10 % 3", "1"),
        ("1e3/7", "142.857142857"),
        ("6 × 7 ÷ 2", "21"),  # noqa: RUF001
        ("2*pi", "6.28318530718"),
        ("=pi", "3.14159265359"),  # = forces a bare constant
        ("= 42", "42"),
        ("-0*1", "0"),
        ("2^40", "1099511627776"),  # integers below 1e15 print in full
        ("2^60", "1.15292150461e+18"),
        ("5 ft in m", "1.524 m"),
        ("100 km to mi", "62.1371 mi"),
        ("72 f in c", "22.2222 °C"),
        ("3 cups in ml", "720 mL"),
        ("1 GB in MB", "1000 MB"),
        ("1 Mb in kB", "125 kB"),  # case picks bits vs bytes
        ("1 GiB in bytes", "1073741824 B"),
        ("5 in in cm", "12.7 cm"),  # inch unit before the "in" separator
        ("2*3kg to lb", "13.2277 lb"),
    ],
)
def test_calc(seek: tuple[str, str], text: str, expected: str) -> None:
    """Arithmetic and unit conversions print their answer."""
    result = run(seek, "--calc", text)
    assert (result.returncode, result.stdout) == (0, f"{expected}\n")


@pytest.mark.parametrize(
    "texts",
    [
        "2026|-5|pi||=",  # bare numbers and constants
        "2026 - Test|2026-01-15|1.2.3|v1.2|find.swift|100%|2e|007+1",  # file names and dates
        "1/0|0/0|10 % 0|10^999|sqrt(-1)|ln(0)",  # no finite answer
        "5 kg in m|notes in m|5 ft in|ft in m|5 parsecs in m",  # bad conversions
        "(1+2|1+|sqrt 2|foo(2)|2 & 3",  # malformed
    ],
)
def test_calc_rejects(seek: tuple[str, str], texts: str) -> None:
    """Anything that is no calculation, or has no answer, exits 1 without output."""
    for text in texts.split("|"):
        result = run(seek, "--calc", text)
        assert (result.returncode, result.stdout) == (1, ""), text


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        (".pdf", [EXAMPLES]),
        (".SVG .json", [WIKI_JSON, BANNER]),
        (".app", [LAUNCHER]),  # folders have extensions too
        ("dir:wiki", [WIKI]),
        ("file: wiki", [BANNER, WIKI_JSON]),
        ("in:/users/me/Doc examples", [OLD, EXAMPLES]),  # case-insensitive path prefix
        *[  # folder contents only, never the wiki folder itself
            (f"in:{folder}", [WIKI_JSON, BANNER])
            for folder in ("dev/wiki", WIKI[:-1], WIKI, WIKI[:-3])
        ],
        ("in:toolkits swift", [FIND]),
        ("in:dev .swift file:", [PACKAGE, FIND]),
        (".pdf .txt in:misc", [EXAMPLES]),
        ("in: dir: wiki", [WIKI]),  # a bare in: filters nothing
        ("kind:code", [WIKI_JSON, PACKAGE, FIND]),
        ("kind:doc examples", [OLD, EXAMPLES]),
        ("kind:im", [BANNER]),  # unique prefix
        *[
            (text, [WIKI, BANNER, WIKI_JSON])  # filter nothing: ambiguous kind, bare -
            for text in ("kind:a wiki", "wiki -", "wiki -.", 'wiki ""', 'wiki "', 'wiki -"')
        ],
        ("wiki -banner", [WIKI, WIKI_JSON]),
        # quoted text must appear as is (case-insensitive), spaces and / included
        *[
            (text, [EXAMPLES])
            for text in ('"2026 - test"', '"TEST - E', '"2026 - test" examples')
        ],
        ('"i/p"', [WIKI_JSON]),  # fuzzy i/p also finds wiki-banner.svg
        ('"bnr"', []),  # fuzzy bnr finds wiki-banner.svg
        ('5" plan', []),  # a quote inside a token is a plain letter
        ('wiki -"wiki-"', [WIKI, WIKI_JSON]),
        *[(text, [OLD]) for text in ("examples -.pdf", "examples -in:misc")],
        # an escaped space stays inside the excluded folder, which does not exist
        ("examples -in:/users/me/documents/n\\ o", [OLD, EXAMPLES]),
        ("wiki -kind:code", [WIKI, BANNER]),
        ("-wiki .json .svg", []),
        ("1launcher -in:library", [LAUNCHER, LAUNCHER_CONFIG]),
        ("-users", [LAUNCHER]),  # a word anywhere in the path
        *[(text, [PLAN]) for text in ("in:über", "in:/Users/me/Documents/ÜBER")],
        *[(text, []) for text in ("zzz", "seek nonexistent", "")],  # unmatched, empty
    ],
)
def test_results(seek: tuple[str, str], text: str, expected: list[str]) -> None:
    """Queries return exactly these paths; filters restrict, the rest is fuzzy text."""
    assert query(seek, text) == expected


@pytest.mark.parametrize(
    ("paths", "text", "expected"),
    # the term's last letter stays in the name, not the extension, so .mdx/.rst keep rank
    [
        (
            ["/x/notes_s.md", "/x/notes.rst", "/x/notes.mdx"],
            "notes",
            ["/x/[notes].rst", "/x/[notes].mdx", "/x/[notes]_s.md"],
        ),
        (["/x/report.mdx", "/x/report.txt"], "report", ["/x/[report].mdx", "/x/[report].txt"]),
        (
            ["/x/wiki/", "/x/wiki.md"],
            "dir:wiki",
            ["/x/[wiki]/"],
        ),  # filter tokens aren't matched
        (
            ["/x/seekbar.md", "/x/SeekBar.md"],
            "sb",
            ["/x/[S]eek[B]ar.md", "/x/[s]eek[b]ar.md"],
        ),  # camelCase
        (
            ["/x/SEEKBARS.md", "/x/seekbar.md"],
            "sb",
            ["/x/[s]eek[b]ar.md", "/x/[S]EEK[B]ARS.md"],
        ),  # all caps is no camelCase boundary, so the shorter name wins
    ],
)
def test_highlights(
    seek: tuple[str, str], tmp_path: Path, paths: list[str], text: str, expected: list[str]
) -> None:
    """Matched letters are the tightest match ending in the file name, filters excluded."""
    index_path = write_index(tmp_path, paths)
    assert query(seek, text, "--highlight", index_path=index_path) == expected


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("in:~/seek-test", ["seek-test/a.txt"]),  # not the folder, not /elsewhere/~/...
        ("in:~/seek-test/", ["seek-test/a.txt"]),
        ("in:~", ["seek-test/", "seek-test/a.txt"]),  # ~ means ~/: not the sibling ~2/
        ("in:~/SEEK-T", ["seek-test/a.txt"]),  # partial, case-insensitive
    ],
)
def test_in_filter_expands_home(
    seek: tuple[str, str], tmp_path: Path, text: str, expected: list[str]
) -> None:
    """in:~ and in:~/... match only what is inside the home directory or folder."""
    home = os.path.expanduser("~")
    paths = [f"{home}/seek-test/a.txt", f"{home}/seek-test/", f"{home}2/x.txt"]
    index_path = write_index(tmp_path, [*paths, f"/elsewhere{home}/seek-test/b.txt"])
    found = query(seek, text, "--limit", "10", index_path=index_path)
    assert sorted(found) == sorted(f"{home}/{name}" for name in expected)


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("in:/n/über", ["/n/Über/a.txt"]),  # folded query, NFD path padded with 0 bytes
        ("in:über", ["/n/Über/a.txt"]),
        ("in:/n/ü", ["/n/Über/a.txt"]),
        (".päd", ["/n/x.päd"]),  # NFD extension
        *[
            (text, ["/n/x.päd", "/n/other/b.txt"]) for text in ("-über", "-in:über")
        ],  # exclusions
        ("-.päd", ["/n/other/b.txt", "/n/Über/a.txt"]),
        ("in:/n/u", []),  # ü is not u
    ],
)
def test_filters_match_nfd_paths(
    seek: tuple[str, str], tmp_path: Path, text: str, expected: list[str]
) -> None:
    """in: and extension filters see through the padding of NFD-stored names."""
    index_path = write_index(
        tmp_path, [nfd("/n/Über/a.txt"), nfd("/n/x.päd"), "/n/other/b.txt"]
    )
    assert [nfd(line) for line in query(seek, text, index_path=index_path)] == [
        nfd(path) for path in expected
    ]


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("mod:2d", ["new", "dir/"]),  # folders count for age
        ("mod:2 eek", ["week"]),  # no unit: filters nothing
        ("mod:12h", ["new"]),
        ("mod:1w", ["new", "dir/", "week"]),
        ("mod: eek", ["week"]),  # mod: still being typed filters nothing
        (">1kb", ["big"]),  # size filters skip folders
        ("<1k", ["new", "week"]),
        (">1.5k", []),
        ("mod:2d <1k", ["new"]),
        ("dir: >1b", ["big", "new", "week"]),  # a size filter means files, in either order
        (">1b dir:", ["big", "new", "week"]),
        ("mod:1y", ["new", "dir/", "week", "big"]),  # without words: newest first
        ("<1k mod:1y", ["new", "week"]),  # with mod: too
    ],
)
def test_age_and_size_filters(
    seek: tuple[str, str], aged_index: str, text: str, expected: list[str]
) -> None:
    """mod: keeps recently modified paths, > and < keep files above or below a size."""
    folder = os.path.dirname(aged_index)
    for index_path in (aged_index, f"{aged_index}.bin"):  # read live, stored in the index
        found = query(seek, text, "--limit", "10", index_path=index_path)
        assert found == [f"{folder}/t/{name}" for name in expected]  # largest first for sizes


def test_stored_dates_and_sizes(seek: tuple[str, str], tmp_path: Path) -> None:
    """Stored dates and sizes need an event to change, but for paths changed within a day."""
    now, day = time.time(), 86400
    paths = [f"{tmp_path}/{name}" for name in ("log", "note")]
    for path, days in zip(paths, (0.5, 5), strict=True):
        open(path, "w").close()
        os.utime(path, (now - days * day, now - days * day))
    index_path = write_index(tmp_path, paths)
    run(seek, "--build-index", index_path, f"{index_path}.bin", check=True)
    for path in paths:
        with open(path, "w") as file:
            file.write("x" * 2000)

    def found(*flags: str) -> list[list[str]]:
        texts = ("mod:1h", ">1kb")
        return [query(seek, text, *flags, index_path=f"{index_path}.bin") for text in texts]

    assert found() == [paths[:1]] * 2  # macOS reports writes to an open log only on close
    assert [sorted(rows) for rows in found("--touched", paths[1])] == [paths] * 2
    os.remove(paths[0])
    assert found("--touched", paths[1]) == [paths[1:]] * 2


def test_mod_rank_far_dates(seek: tuple[str, str], tmp_path: Path) -> None:
    """mod: ranks mtimes in 2100 and 1900 without overflowing, the future one first."""
    paths = {f"{tmp_path}/future.app": 4102444800, f"{tmp_path}/old": -2208988800}
    os.makedirs(f"{tmp_path}/future.app")
    open(f"{tmp_path}/old", "w").close()
    for path, mtime in paths.items():
        os.utime(path, (mtime, mtime))
    indexed = [f"{tmp_path}/future.app/", f"{tmp_path}/old"]  # folders end in /
    assert query(seek, "mod:200y", index_path=write_index(tmp_path, indexed)) == indexed


@pytest.mark.parametrize(
    ("text", "expected_first"),
    [
        ("{tmp}/b.txt", "b.txt"),  # pinned above b.txt.bak, which usage ranks first
        ("  {tmp}//b.txt/ ", "b.txt"),  # repeated slashes, as in: takes them
        ("{tmp}/B.TXT", "b.txt"),  # case-insensitive, as APFS
        ("{tmp}/new\\ dir", "new dir/"),  # terminal-escaped space
        ("{tmp}/b.tx", "b.txt.bak"),  # a partial path pins nothing
    ],
)
def test_pasted_path_comes_first(
    seek: tuple[str, str], tmp_path: Path, text: str, expected_first: str
) -> None:
    """A pasted path that is in the index is the top result."""
    names = ("b.txt", "b.txt.bak", "a/b.txt", "new dir/", "new dir.zip")
    index_path = write_index(tmp_path, [f"{tmp_path}/{name}" for name in names])
    # usage (of existing paths only) ranks these supersets of the pasted text first
    # unless the pin works
    usage = {f"{tmp_path}/{name}": (50, 0.0) for name in ("b.txt.bak", "new dir.zip")}
    for path in usage:
        open(path, "w").close()
    usage_path = write_usage(tmp_path, usage)
    flags = ("--limit", "3", "--usage", usage_path)
    found = query(seek, text.format(tmp=tmp_path), *flags, index_path=index_path)
    assert found[0] == f"{tmp_path}/{expected_first}"
    assert len(found) == len(set(found)) == 3


@pytest.mark.parametrize(
    ("text", "expected_first"),
    [
        ("seek", "repo/seek/"),  # git project beats same-name folders, even a fresher one
        ("seek.txt", "notes/seek.txt"),  # files are unaffected
    ],
)
def test_git_projects_first(
    seek: tuple[str, str], tmp_path: Path, text: str, expected_first: str
) -> None:
    """Folders holding a .git directory rank above other folders of the same name."""
    for folder in ("a/seek", "repo/seek/.git", "b/seek", "notes"):
        os.makedirs(f"{tmp_path}/{folder}")
    open(f"{tmp_path}/notes/seek.txt", "w").close()
    old = time.time() - 60 * 86400
    os.utime(f"{tmp_path}/repo/seek", (old, old))  # a/ and b/seek were modified today
    paths = ["a/seek/", "b/seek/", "notes/seek.txt", "repo/seek/"]
    index_path = write_index(tmp_path, [f"{tmp_path}/{path}" for path in paths])
    assert query(seek, text, index_path=index_path)[0] == f"{tmp_path}/{expected_first}"


def test_content_snippets(
    seek: tuple[str, str], fake_mdfind: tuple[dict[str, str], str], tmp_path: Path
) -> None:
    """--snippets prints the first line with a query word prefix, cut around the match."""
    env, _ = fake_mdfind
    long_line = "x" * 50 + " the Example total " + "y" * 200
    files = {
        "a.txt": "intro\ncounterexample is not a word start\nSee EXAMPLES for 2026\n",
        "b.md": f"{long_line}\n",
        "c.bin": "example\0binary",
        "d.txt": "no match here\n",
    }
    for name, text in files.items():
        with open(f"{tmp_path}/{name}", "w") as file:
            file.write(text)
    with open(f"{tmp_path}/out", "wb") as file:
        file.write(b"".join(f"{tmp_path}/{name}\0".encode() for name in files))
    env["FAKE_MDFIND_OUT"] = f"{tmp_path}/out"
    result = run(
        seek, "--query", "?example", "--limit", "10", "--snippets", env=env, check=True
    )
    snippets = {
        os.path.basename(path): snippet
        for path, snippet in (line.split("\t") for line in result.stdout.splitlines())
    }
    start = long_line.index("Example") - 30  # 30 characters of context before the match
    assert snippets == {
        "a.txt": "See EXAMPLES for 2026",
        "b.md": "…" + long_line[start : start + 120],
        "c.bin": "",
        "d.txt": "",
    }
    result = run(seek, "find", "--json", "?example", env=env, check=True)
    found = {os.path.basename(item["path"]): item for item in json.loads(result.stdout)}
    assert {name: item.get("line", "") for name, item in found.items()} == snippets
    assert found["b.md"]["size"] == len(long_line) + 1


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("ada", "Ada Lovelace\tada@example.com\t+44 20"),
        ("LOVE", "Ada Lovelace\tada@example.com\t+44 20"),
        ("a lo", "Ada Lovelace\tada@example.com\t+44 20"),  # each word starts a name word
        ("renee", "Renée Sample"),  # accents ignored
        ("test", "Renée Sample"),  # organization
        ("al l", "Al Li"),  # shortest name first
        ("al", None),  # too short
        ("ada .pdf", None),  # filters mean a file search
        ("~/ada", None),
        ("zed", None),
    ],
)
def test_contact_matching(
    seek: tuple[str, str], tmp_path: Path, text: str, expected: str | None
) -> None:
    """Every query word must start a word of the contact's name or organization."""
    contacts = [
        {
            "name": "Ada Lovelace",
            "organization": "",
            "detail": ["ada@example.com", "+44 20"],
        },
        {"name": "Renée Sample", "organization": "Test", "detail": []},
        {"name": "Al Li", "organization": "", "detail": []},
        {"name": "Alan Turing", "organization": "", "detail": []},
    ]
    path = f"{tmp_path}/contacts.json"
    with open(path, "w") as file:
        json.dump([{**contact, "id": str(idx)} for idx, contact in enumerate(contacts)], file)
    result = run(seek, "--contact", text, "--contacts", path)
    assert (result.returncode, result.stdout.strip() or None) == (
        (0, expected) if expected else (1, None)
    )


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        # (title, pane the topic is in, URL after the scheme, query is the exact title)
        (
            "text replacements",
            ("Text replacements", "Keyboard", "Keyboard?TextReplacements", True),
        ),
        ("TEXT REPL", ("Text replacements", "Keyboard", "Keyboard?TextReplacements", False)),
        ("repl text", ("Text replacements", "Keyboard", "Keyboard?TextReplacements", False)),
        ("keyboard", ("Keyboard", "", "Keyboard", True)),  # pane before "Keyboard shortcuts"
        # pane before Accessibility > Display
        ("display", ("Displays", "", "Displays", False)),
        # title prefix before word prefix, though longer; spaces in anchors get percent-encoded
        ("zoom", ("Zoom options for windows", "Accessibility", "A11y?Zoom%20Options", False)),
        # shorter title first
        ("screen", ("Screen zoom", "Accessibility", "A11y?zoom", False)),
        # keywords count for 2+ word queries only, whole words
        (
            "magnify screen",
            ("Zoom options for windows", "Accessibility", "A11y?Zoom%20Options", False),
        ),
        ("magnify", None),
        ("magnif screen", None),
        ("wifi", ("Wi\u2011Fi", "", "WiFi", True)),  # macOS spells it with U+2011
        ("te", None),  # too short
        ("keyboard .pdf", None),  # filters mean a file search
        ("trackpad", None),  # not a Settings extension
    ],
)
def test_settings_matching(
    seek: tuple[str, str], tmp_path: Path, text: str, expected: tuple | None
) -> None:
    """Settings rank by title prefix, word prefix, keywords, then panes and shorter titles."""

    def appex(name: str, display: str, terms: dict | None = None, point: str = "") -> None:
        contents = f"{tmp_path}/{name}.appex/Contents"
        os.makedirs(f"{contents}/Resources/en.lproj")
        info = {
            "CFBundleIdentifier": f"com.example.{name}",
            "CFBundleDisplayName": display,
            "CFBundlePackageType": "XPC!",
            "EXAppExtensionAttributes": {
                "EXExtensionPointIdentifier": point or "com.apple.Settings.extension.ui",
                "SettingsExtensionAttributes": {"searchTermsFileName": name} if terms else {},
            },
        }
        with open(f"{contents}/Info.plist", "wb") as file:
            plistlib.dump(info, file)
        if terms:  # anchor -> topics, as in the .searchTerms files under ExtensionKit
            groups = {
                anchor: {"localizableStrings": [{"title": title, "index": index, **extra}]}
                for anchor, (title, index, extra) in terms.items()
            }
            with open(f"{contents}/Resources/en.lproj/{name}.searchTerms", "wb") as file:
                plistlib.dump(groups, file)

    appex(
        "Keyboard",
        "Keyboard",
        {
            # non-string values such as portableOnly must not drop the entry
            "TextReplacements": (
                "Text replacements",
                "replace, substitute",
                {"portableOnly": True},
            ),
            "Shortcuts": ("Keyboard shortcuts", "", {}),
        },
    )
    appex("Displays", "Displays")
    appex(
        "A11y",
        "Accessibility",
        {
            "display": ("Display", "", {}),
            "Zoom Options": ("Zoom options for windows", "magnify, screen", {}),
            "zoom": ("Screen zoom", "", {}),
            "readers": ("Screen readers and captions", "", {}),
        },
    )
    appex("WiFi", "Wi\u2011Fi")
    appex("Trackpad", "Trackpad", point="com.apple.other.extension")
    result = run(seek, "--setting", text, "--settings-dir", str(tmp_path))
    if expected is None:
        assert (result.returncode, result.stdout) == (1, "")
        return
    title, pane, url, exact = expected
    line = (
        f"{title}\t{pane}\tx-apple.systempreferences:com.example.{url}\t{str(exact).lower()}"
    )
    assert (result.returncode, result.stdout) == (0, f"{line}\n")


@pytest.fixture
def fake_mdfind(tmp_path: Path) -> tuple[dict[str, str], str]:
    """A fake mdfind first on PATH that records its arguments and prints $FAKE_MDFIND_OUT."""
    script = f"{tmp_path}/bin/mdfind"
    os.makedirs(os.path.dirname(script))
    with open(script, "w") as file:
        file.write(
            f'#!/bin/sh\nprintf "%s\\n" "$@" > {tmp_path}/args\n'
            'cat "$FAKE_MDFIND_OUT"\nexit $FAKE_MDFIND_STATUS\n'
        )
    os.chmod(script, 0o700)
    env = {
        **os.environ,
        "PATH": f"{tmp_path}/bin:{os.environ['PATH']}",
        "FAKE_MDFIND_STATUS": "0",
    }
    return env, f"{tmp_path}/args"


def content_query(
    seek: tuple[str, str], text: str, env: dict[str, str], limit: str = "5"
) -> subprocess.CompletedProcess[str]:
    """Run a query with env, e.g. a fake mdfind on PATH."""
    return run(seek, "--query", text, "--limit", limit, env=env)


def test_content_search_via_mdfind(
    seek: tuple[str, str], fake_mdfind: tuple[dict[str, str], str], tmp_path: Path
) -> None:
    """?words query Spotlight content per word, newest first, folders with a slash."""
    env, args_file = fake_mdfind
    now = time.time()
    paths = {"old.pdf": 300, "new.txt": 10, "Library/log.txt": 0, "folder": 100}
    for name, age in paths.items():
        path = f"{tmp_path}/{name}"
        os.makedirs(path if name == "folder" else os.path.dirname(path), exist_ok=True)
        if name != "folder":
            open(path, "w").close()
        os.utime(path, (now - age, now - age))
    out_file = f"{tmp_path}/out"
    with open(out_file, "wb") as file:  # NUL-separated (-0), a path with a newline is skipped
        file.write(
            b"\0".join(f"{tmp_path}/{name}".encode() for name in [*paths, "a\nb"]) + b"\0"
        )
    env["FAKE_MDFIND_OUT"] = out_file
    result = content_query(seek, '  ?Example 2026-01 a"b', env)
    assert result.returncode == 0, result.stderr
    with open(args_file) as file:
        args = file.read().splitlines()
    words = ["Example", "2026", "01", "a", "b"]  # split where Spotlight tokenizes: no escaping
    assert args == ["-0", " && ".join(f'kMDItemTextContent == "{word}*"cdw' for word in words)]
    # newest first, Library last
    expected = ["new.txt", "folder/", "old.pdf", "Library/log.txt"]
    assert result.stdout.splitlines() == [f"{tmp_path}/{name}" for name in expected]
    assert content_query(seek, "?Example", env, limit="2").stdout.splitlines() == [
        f"{tmp_path}/{name}" for name in expected[:2]
    ]


def test_content_search_errors(
    seek: tuple[str, str], fake_mdfind: tuple[dict[str, str], str]
) -> None:
    """A bare ? runs nothing; a failing mdfind is reported, not shown as no results."""
    env, args_file = fake_mdfind
    env["FAKE_MDFIND_OUT"] = "/dev/null"
    result = content_query(seek, "? ", env)
    assert (result.returncode, result.stdout, os.path.isfile(args_file)) == (0, "", False)
    env["FAKE_MDFIND_STATUS"] = "3"
    result = content_query(seek, "?example", env)
    assert result.returncode == 1
    assert "mdfind failed (3)" in result.stderr


def test_content_search_real_spotlight(seek: tuple[str, str]) -> None:
    """The real mdfind accepts the query: a common word finds <= --limit absolute paths."""
    status = subprocess.run(["mdutil", "-s", "/"], check=True, capture_output=True, text=True)
    if "Indexing enabled" not in status.stdout:
        pytest.skip("Spotlight indexing is off")
    result = content_query(seek, "?the", dict(os.environ), limit="3")
    assert result.returncode == 0, result.stderr
    lines = result.stdout.splitlines()
    assert 0 < len(lines) <= 3
    assert all(line.startswith("/") for line in lines)


def changes(seek: tuple[str, str], paths: list[str], *flags: str) -> list[str]:
    """Paths whose ItemCreated FSEvent the live watcher counts as an index change."""
    return run(seek, "--watch", *flags, *paths, check=True).stdout.splitlines()


WATCH_CASES = [
    ("/Users/me/dev/notes.md", True),
    ("/Applications/Foo.app", True),
    ("/Users/me/Library/Application Support/x", True),
    ("/Users/me/Library/Mobile Documents/com~apple~CloudDocs/a.pdf", True),  # iCloud Drive
    ("/Users/me/.config/new-tool", True),
    ("/Users/me/.cache/seek/paths.txt", False),  # the index write must not retrigger
    ("/Users/me/.cache/seek/paths.txt.tmp.123", False),
    ("/private/var/folders/x/y", False),
    ("/Library/Developer/CommandLineTools/x", False),
    ("/SystemX/file", True),  # root excludes match whole components only
    ("/Users/me/dev/app/node_modules/pkg/index.js", False),
    ("/Users/me/dev/repo/.git/index.lock", False),
    ("/Applications/Foo.app/Contents/Info.plist", False),
    ("/Users/me/Foo.bundle/x", False),
    ("/Users/me/Foo.bundle", True),
    ("/Library/Frameworks/X.framework", False),
    ("/Users/me/Library/Containers/com.x/Data", False),
    ("/Users/me/Library/Group Containers/x", False),
    ("/Users/me/dev/proj/target-notes.md", True),
    ("/Users/me/Movies/Trip.fcpbundle/Shots/x", False),  # Final Cut library internals
    ("/Users/me/Movies/Trip.fcpbundle", True),
]


def test_watch_filter(seek: tuple[str, str]) -> None:
    """Live index ignores events under the built-in excludes."""
    paths = [path for path, _ in WATCH_CASES]
    assert changes(seek, paths) == [path for path, counts in WATCH_CASES if counts]


COVERS_CASES = [  # folder, whether the index holds its contents (else an in: there scans it)
    ("/", True),
    ("/Volumes", True),  # its drives are indexed
    ("/Volumes/Drive", True),
    ("/Volumes/Drive/x", True),
    ("/Volumes/.timemachine/x", False),  # hidden volumes are no drives
    ("/Volumes/Skip", False),  # an excluded drive
    ("/Applications", True),
    ("/Applications/Foo.app", False),
    ("/Users/me/Library/Application Support/x", True),
    ("/Users/me/Library/Containers/x", False),
    ("/Users/me/dev/app/node_modules", False),
    ("/opt", True),
    ("/opt/homebrew", False),
    ("/System/Library", False),
    ("/Users/me/Skip", False),  # Settings folder
    ("/Users/me/Skip-not", True),
    ("/Users/me/Pics.photoslibrary", False),  # Settings name glob
]


def test_folder_coverage(seek: tuple[str, str]) -> None:
    """Folders whose contents index.sh indexes, so in: there needs no folder scan."""
    flags = ["--contents", "--drive", "/Volumes/Drive", "--drive", "/Volumes/Skip"]
    flags += ["--exclude", "/Users/me/Skip", "--exclude", "/Volumes/Skip"]
    paths = [path for path, _ in COVERS_CASES]
    assert changes(seek, paths, *flags, "--exclude", "*.photoslibrary") == [
        path for path, covered in COVERS_CASES if covered
    ]


def test_folder_scan_reuse(seek: tuple[str, str], tmp_path: Path) -> None:
    """A finished scan serves in: folders inside it, others rescan, issues go to stderr."""
    snap, other = f"{tmp_path}/snap", f"{tmp_path}/other"
    for path in (f"{snap}/a/alpha.md", f"{other}/beta.md"):
        os.makedirs(os.path.dirname(path))
        open(path, "w").close()
    os.makedirs(f"{snap}/locked")
    os.chmod(f"{snap}/locked", 0)
    texts = [
        f'in:{snap} "alpha"',
        f'in:{snap}/a "alpha"',
        f'IN:{snap}//a/ "alpha"',  # case, doubled and trailing slashes
        f'-in:{snap} "alpha"',  # excluding is no in: folder: the index, without the scan
        f'in:{other} "beta"',
        f'in:{snap}/a "alpha"',
    ]
    try:
        result = run(
            seek, "--query", "\n".join(texts), "--queries", "--index", seek[1], check=True
        )
    finally:
        os.chmod(f"{snap}/locked", 0o700)
    unreadable = "1 folder unreadable (Full Disk Access?)"
    scans = [f"scanning {snap}", unreadable, f"scanning {other}", f"scanning {snap}/a"]
    assert result.stderr.splitlines() == scans
    alpha = [f"{snap}/a/alpha.md"]
    hits = [line for line in result.stdout.splitlines() if not line.startswith("# ")]
    assert hits == [*alpha, *alpha, *alpha, f"{other}/beta.md", *alpha]


@pytest.mark.parametrize(
    ("text", "flags", "expected"),
    [
        ('in:{snap} "notes"', (), ["{snap}/Users/me/notes.txt"]),
        ('in:{snap}/USERS/me "notes"', (), ["{snap}/USERS/me/notes.txt"]),  # root as typed
        ('in:{link}/Users "notes"', (), ["{link}/Users/me/notes.txt"]),  # symlink kept
        # the index holds this repo, but not under the symlink's path
        ('in:{repo} "seek/index.sh"', (), ["{repo}/apps/seek/index.sh"]),
        ("in:{snap} in:{snap}/Users/me .py", (), ["{snap}/Users/me/proj/main.py"]),
        ('in:{snap} "index"', (), []),  # node_modules excluded below the root
        (
            'in:{snap}/Users/me/proj/node_modules "index"',
            (),
            ["{snap}/Users/me/proj/node_modules/pkg/index.js"],
        ),
        ('in:{snap} "notes"', ("--exclude", "*.txt"), []),  # Settings excludes apply
        ('in:{snap}/Use "notes"', (), []),  # partly typed: no such folder, nothing indexed
        ('in:snap "notes"', (), []),  # relative in: only filters the index
    ],
)
def test_folder_scan_results(
    seek: tuple[str, str],
    tmp_path: Path,
    text: str,
    flags: tuple[str, ...],
    expected: list[str],
) -> None:
    """An in: folder the index skips (tmp_path is under /private) is scanned and searched."""
    # quoted terms: fuzzy ones would match most of the long tmp_path
    snap, link, repo = f"{tmp_path}/snap", f"{tmp_path}/link", f"{tmp_path}/repo"
    for rel_path in (
        "Users/me/notes.txt",
        "Users/me/proj/main.py",
        "Users/me/proj/node_modules/pkg/index.js",
    ):
        os.makedirs(os.path.dirname(f"{snap}/{rel_path}"), exist_ok=True)
        open(f"{snap}/{rel_path}", "w").close()
    os.symlink(snap, link)
    os.symlink(ROOT, repo)
    found = query(seek, text.format(snap=snap, link=link, repo=repo), *flags)
    assert found == [path.format(snap=snap, link=link, repo=repo) for path in expected]


def test_folder_scan_is_complete(seek: tuple[str, str], tmp_path: Path) -> None:
    """A scan large enough to show partial results along the way ends with every path."""
    paths = [f"{tmp_path}/{'long-name' * 15}{idx}" for idx in range(3000)]
    for path in paths:
        open(path, "w").close()
    found = query(seek, f'in:{tmp_path} "long"', "--limit", "5000")
    assert sorted(found) == sorted(paths)


def test_icon_script_writes_iconset(tmp_path: Path) -> None:
    """icon.swift draws all ten iconset ONGs, square, at their pixel sizes."""
    out_dir = f"{tmp_path}/Seek.iconset"
    subprocess.run(["swift", f"{ROOT}/apps/seek/icon.swift", out_dir], check=True)
    expected = {}
    for points in (16, 32, 128, 256, 512):
        expected[f"icon_{points}x{points}.png"] = (points, points)
        expected[f"icon_{points}x{points}@2x.png"] = (2 * points, 2 * points)
    sizes = {}
    for name in os.listdir(out_dir):
        with open(f"{out_dir}/{name}", "rb") as file:
            header = file.read(24)  # PNG signature, then the IHDR chunk with width and height
        sizes[name] = (
            int.from_bytes(header[16:20], "big"),
            int.from_bytes(header[20:24], "big"),
        )
    assert sizes == expected


def test_watch_filter_user_excludes(seek: tuple[str, str]) -> None:
    """Settings excludes silence the watcher: folders (with ~) and name globs at any depth."""
    home = os.path.expanduser("~")
    paths = [
        f"{home}/Movies/clip.mov",
        f"{home}/Movies",
        f"{home}/MoviesX/a",  # whole components only
        "/Users/me/Pictures/My.photoslibrary/db",
        "/Users/me/Pictures/a.jpg",
        "/data/big set/x",
    ]
    excludes = ("~/Movies/", "*.photoslibrary", "/data/big set")
    flags = [arg for exclude in excludes for arg in ("--exclude", exclude)]
    assert changes(seek, paths, *flags) == [f"{home}/MoviesX/a", "/Users/me/Pictures/a.jpg"]


def test_watch_filter_drives(seek: tuple[str, str]) -> None:
    """Only changes inside connected, included drives count under /Volumes."""
    paths = [
        "/Volumes/Drive/clip.mov",
        "/Volumes/Drive/Private/a.txt",  # Settings exclude on the drive
        "/Volumes",  # mount notifications cover both this and the mount point
        "/Volumes/Drive",
        "/Volumes/Drive/.Spotlight-V100/store.db",
        "/Volumes/Drive/.Trashes/501/old.mov",
        "/Volumes/Drive/Library/Containers/com.x/Data",
        "/Volumes/Drive/bad\nname",
        "/Volumes/Drive/Edit.fcpbundle/Shots/x",
        "/Volumes/DriveX/clip.mov",  # whole components only
        "/Volumes/Recovery/x",
        "/Volumes/Macintosh HD/Users/me/a.txt",
    ]
    flags = ("--drive", "/Volumes/Drive", "--exclude", "/Volumes/Drive/Private")
    assert changes(seek, paths, *flags) == ["/Volumes/Drive/clip.mov"]
    assert changes(seek, paths, *flags, "--exclude", "/Volumes") == []
    # gone and not indexed: nothing to do, unless a running scan may have seen it before
    assert changes(seek, paths, *flags, "--index", seek[1]) == []
    scanning = (*flags, "--index", seek[1], "--scanning")
    assert changes(seek, paths, *scanning) == ["/Volumes/Drive/clip.mov"]


@pytest.mark.parametrize(
    ("event", "expected"),
    [
        ("created", ["patch /Users/me/new", "patch /Volumes/target/Library/song"]),
        ("modified", []),
        # what a folder holds is unknown after events in it were merged, or after a rename
        ("subtree", ["rescan /Users/me/new", "rescan /Volumes/target/Library/song"]),
        ("renamed", ["patch /Users/me/new", "patch /Volumes/target/Library/song"]),
        ("dropped", ["reindex /", "reindex /Volumes/Library", "reindex /Volumes/target"]),
    ],
)
def test_watch_batch(
    seek: tuple[str, str], tmp_path: Path, event: str, expected: list[str]
) -> None:
    """Each kind of event asks for the least work that repairs the index, also on drives."""
    drives = ("/Volumes/target", "/Volumes/Library")  # named like excluded folders
    flags = [
        "--roots",
        "--event",
        event,
        *(arg for drive in drives for arg in ("--drive", drive)),
    ]
    paths = ["/Users/me/new", "/Volumes/target/.Trashes/x", "/Volumes/target/Library/song"]
    assert changes(seek, [*paths, "/Volumes/Other/x"], *flags) == expected
    if event == "subtree":  # of a whole drive, and of everything
        assert changes(seek, [drives[0]], *flags) == [f"reindex {drives[0]}"]
        everything = ["reindex /", "reindex /Volumes/Library", "reindex /Volumes/target"]
        assert (
            changes(seek, ["/"], *flags) == changes(seek, ["/Volumes"], *flags) == everything
        )
    if event == "renamed":  # indexed before and after, yet it may hold other files now
        index_path = write_index(tmp_path, ["/usr/bin/"])
        assert changes(seek, ["/usr/bin"], *flags, "--index", index_path) == [
            "rescan /usr/bin",
            "touch /usr/bin",
        ]


@pytest.mark.parametrize(
    ("event", "expected"),
    [
        ("modified", ["touch /x/a.txt"]),
        ("created", ["touch /x", "touch /x/a.txt"]),  # /x/new.tmp is gone again
    ],
)
def test_watch_touched(
    seek: tuple[str, str], tmp_path: Path, event: str, expected: list[str]
) -> None:
    """Indexed paths get a new date, as does the folder something came or went in."""
    index_path = write_index(tmp_path, ["/x/", "/x/a.txt"])
    flags = ("--roots", "--event", event, "--index", index_path)
    # a scan must not hide changes to files only indexed because they were opened
    for extra in ((), ("--scanning", "--exclude", "/x")):
        found = changes(seek, ["/x/a.txt", "/x/new.tmp"], *flags, *extra)
        assert [line for line in found if line.startswith("touch")] == expected


@pytest.mark.parametrize("mapped", [False, True], ids=["text-index", "mapped-index"])
def test_live_patch(seek: tuple[str, str], tmp_path: Path, mapped: bool) -> None:
    """Patching the watcher's changed paths gives the index a fresh scan would."""

    def listing(root: str) -> list[str]:  # as fd lists it: folders with a trailing "/"
        found = []
        for dir_path, dir_names, file_names in os.walk(root):
            dir_names[:] = [name for name in dir_names if name != "node_modules"]
            found += [f"{dir_path}/{name}/" for name in dir_names]
            found += [f"{dir_path}/{name}" for name in file_names]
        return sorted(found)

    # under /tmp, as the watcher ignores /private where tmp_path lives
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="seekpatch") as root:
        for rel_path in (
            "a/sub/y.md",
            "a/x.md",
            "b.txt",
            "keep/k.md",
            "redo/gone.md",
            "redo/old.md",
            "case.md",
        ):
            os.makedirs(os.path.dirname(f"{root}/{rel_path}"), exist_ok=True)
            open(f"{root}/{rel_path}", "w").close()
        index_path = write_index(tmp_path, ["/usr/bin/", *listing(root)])
        if mapped:
            run(seek, "--build-index", index_path, f"{index_path}.bin", check=True)
            index_path += ".bin"
        shutil.rmtree(f"{root}/a/sub")
        os.remove(f"{root}/redo/gone.md")
        for rel_path in (
            "c/deep/z.md",
            "c/d.md",
            "c/node_modules/e.js",
            "ünï.md",
            "redo/new.md",
        ):
            os.makedirs(os.path.dirname(f"{root}/{rel_path}"), exist_ok=True)
            open(f"{root}/{rel_path}", "w").close()
        os.rename(f"{root}/b.txt", f"{root}/g.txt")
        os.rename(f"{root}/case.md", f"{root}/Case.md")  # lstat still finds the old spelling
        # c/d.md is also inside the new folder c, keep and k.md are unchanged
        changed = [
            *(
                "a/sub",
                "c",
                "c/d.md",
                "c/node_modules/e.js",
                "b.txt",
                "g.txt",
                "case.md",
                "Case.md",
            ),
            *("ünï.md", "keep", "keep/k.md"),
        ]
        flags = [arg for rel_path in changed for arg in ("--changed", f"{root}/{rel_path}")]
        flags += ["--rescan", f"{root}/redo"]
        name = os.path.basename(root)
        found = query(seek, f'"{name}"', "--limit", "100", *flags, index_path=index_path)
        assert sorted(found) == listing(root)
        assert query(seek, f'"{name}" üNÏ', *flags, index_path=index_path) == [
            f"{root}/ünï.md"
        ]
        # opened paths are looked up in the patched index: added, kept, re-added, removed
        kept = ["ünï.md", "keep/k.md", "redo/old.md"]
        opened = {f"{root}/{rel_path}": (1, days) for days, rel_path in enumerate(kept)}
        usage = write_usage(tmp_path, {**opened, f"{root}/b.txt": (9, 0)})
        assert query(seek, "", "--usage", usage, *flags, index_path=index_path) == list(opened)
        usage = write_usage(tmp_path, {f"{root}/redo/old.md": (9, 0)})
        ranked = query(seek, f'"{name}" .md', "--usage", usage, *flags, index_path=index_path)
        assert ranked[0] == f"{root}/redo/old.md"
        for idx in range(5001):  # over live_patch_max
            open(f"{root}/c/deep/{idx}.md", "w").close()
        result = run(seek, "--query", name, "--index", index_path, "--rescan", f"{root}/c")
        assert (result.returncode, result.stderr) == (3, "Seek: the changes need a reindex\n")


def test_live_reindex(seek: tuple[str, str], tmp_path: Path) -> None:
    """The app's index follows changes made while idle and during scans, losing none."""
    shared = "/Users/Shared"  # index.sh skips /private, which holds all temporary folders
    with tempfile.TemporaryDirectory(dir=shared, prefix="seeklive") as root:
        open(f"{root}/old", "w").close()
        (tmp_path / ".cache/seek").mkdir(parents=True)
        parents = ("/", "/Users", shared)
        siblings = [f"{top.rstrip('/')}/{name}" for top in parents for name in os.listdir(top)]
        skipped = [path for path in siblings if path not in (*parents, root)]
        flags = [arg for path in skipped for arg in ("--exclude", path)]
        env = {**os.environ, "CFFIXED_USER_HOME": str(tmp_path)}
        result = run(seek, "--live-check", root, *flags, env=env)
    steps = (
        "indexed",
        "patched",
        "dated",
        "kept by a reindex that reuses the old scan",
        "dates taken over",
        "every change counts during a scan",
        "dates read again",
        "removed during a scan",
        "scanned",
        "scanned again by itself",
        *("overflow", "overflow"),
    )
    assert result.stdout.splitlines() == [f"{step} true " for step in steps], result.stderr


def scan(
    tmp_path: Path, drives: list[str], *excludes: str, reuse: tuple[str, ...] = ()
) -> list[str]:
    """Run index.sh with / pruned and return only the synthetic drive paths."""
    env = {**os.environ, "SEEK_DRIVES": "\n".join(drives), "SEEK_REUSE": "\n".join(reuse)}
    out_path = tmp_path / "paths.txt"
    prune = [f"/{name}" for name in os.listdir("/")]
    subprocess.run(
        ["zsh", f"{ROOT}/apps/seek/index.sh", out_path, *prune, *excludes], check=True, env=env
    )
    return sorted(
        line for line in out_path.read_text().splitlines() if line.startswith(str(tmp_path))
    )


def test_index_sh_scans_drives(tmp_path: Path) -> None:
    """Index drive roots and contents, respecting excludes."""
    drive = f"{tmp_path}/My Drive (x) [1]"
    for rel_path in (
        "Media/clip.mov",
        "dev/notes.txt",  # / root excludes (/dev, /private, ...) don't apply on a drive
        ".Spotlight-V100/store.db",
        ".Trashes/501/old.mov",
        "Edit.fcpbundle/Shots/x.mov",
        "Private [1]?*/secret.txt",
        "Private [1]a/keep.txt",
        "drop.tmp",
        "bad\nname",
        "Backups.backupdb/old",
    ):
        os.makedirs(os.path.dirname(f"{drive}/{rel_path}"), exist_ok=True)
        open(f"{drive}/{rel_path}", "w").close()
    names = (".Spotlight-V100", ".Trashes", "**/*.fcpbundle/*", "Backups.backupdb", "*.tmp")
    excludes = (f"{drive}/Private [1]?*", "/Media", *names)
    assert scan(tmp_path, [drive], *excludes) == [
        f"{drive}/",
        f"{drive}/Edit.fcpbundle/",
        f"{drive}/Media/",
        f"{drive}/Media/clip.mov",
        f"{drive}/Private [1]a/",
        f"{drive}/Private [1]a/keep.txt",
        f"{drive}/dev/",
        f"{drive}/dev/notes.txt",
    ]

    def scan_folder(root: str) -> list[str]:
        script = f"{ROOT}/apps/seek/index.sh"
        command = ["zsh", script, "--folder", root, *excludes]
        result = subprocess.run(command, check=True, capture_output=True, text=True)
        return sorted(result.stdout.splitlines())

    # --folder (an in: folder scan) lists the same paths below its root, with the same excludes
    listed = scan_folder(drive)
    assert listed == scan(tmp_path, [drive], *excludes)[1:]
    # a root typed in another case keeps that case, and Settings folders below it still apply
    upper = drive.upper()
    assert scan_folder(upper) == [path.replace(drive, upper, 1) for path in listed]


def test_index_reuse(tmp_path: Path) -> None:
    """Only rescan dirty roots, drop unmounted paths and forget the cache on remount."""
    first, second = tmp_path / "First" / "Drive )", tmp_path / "Second" / "Drive )"
    first.mkdir(parents=True)
    second.mkdir(parents=True)
    drives = [str(first), str(second)]
    initial = [f"{first}/", f"{second}/"]
    assert scan(tmp_path, drives) == initial
    (first / "new").touch()
    (second / "clip").touch()
    assert scan(tmp_path, drives, reuse=tuple(drives)) == initial
    assert scan(tmp_path, drives, reuse=("/", str(first))) == [*initial, f"{second}/clip"]
    assert scan(tmp_path, [str(second)], reuse=("/", str(second))) == [
        f"{second}/",
        f"{second}/clip",
    ]
    assert scan(tmp_path, [], reuse=("/",)) == []
    assert scan(tmp_path, drives, reuse=("/",)) == [
        f"{first}/",
        f"{first}/new",
        f"{second}/",
        f"{second}/clip",
    ]


def test_index_clears_stale_temp_files(tmp_path: Path) -> None:
    """A scan deletes what a killed one left behind, but not the file of a running scan."""
    with subprocess.Popen(["true"]) as finished:
        pass
    stale, running, other = (
        tmp_path / f"paths.txt.tmp.{suffix}" for suffix in (finished.pid, os.getpid(), "keep")
    )
    for path in (stale, running, other):
        path.touch()
    with pytest.raises(subprocess.CalledProcessError):
        scan(tmp_path, [], "[")
    assert [path.exists() for path in (stale, running, other)] == [False, True, True]


def test_index_error_preserves_paths(tmp_path: Path) -> None:
    """A malformed glob must not replace a good index with partial output."""
    index = tmp_path / "paths.txt"
    index.write_text("/kept\n")
    with pytest.raises(subprocess.CalledProcessError):
        scan(tmp_path, [], "[")
    assert index.read_text() == "/kept\n"


def test_index_cancel(tmp_path: Path) -> None:
    """Ejecting during a scan leaves neither a partial index nor a large temp file."""
    index = tmp_path / "paths.txt"
    cancel = 'fd() { echo /partial; kill -TERM $$; }; source "$@"'
    result = subprocess.run(
        ["zsh", "-c", cancel, "--", f"{ROOT}/apps/seek/index.sh", index], check=False
    )
    assert result.returncode == -signal.SIGTERM
    assert not index.is_file()
    assert not list(tmp_path.glob("paths.txt.tmp.*"))


def test_oversized_index(seek: tuple[str, str], tmp_path: Path) -> None:
    """Reject an index beyond the 32-bit offset limit before allocating memory."""
    index = tmp_path / "large"
    with open(index, "wb") as file:
        file.truncate(2**31)  # sparse
    result = run(seek, "--query", "x", "--index", str(index))
    assert result.returncode == 1
    assert "cannot read index" in result.stderr


@pytest.mark.parametrize(
    ("n_files", "opened", "collapsed"),
    [(1999, False, False), (2000, False, True), (2000, True, True)],
    ids=["2000-children", "2001-children", "opened-inside"],
)
def test_huge_folders_collapse(
    seek: tuple[str, str], tmp_path: Path, n_files: int, opened: bool, collapsed: bool
) -> None:
    """Folders with >2000 children leave the index (and watcher), except for opened paths."""

    def huge_index(root: str) -> list[str]:
        files = [f"{root}/big/f{idx}.dat" for idx in range(n_files)]  # plus sub/
        big = [f"{root}/big/", f"{root}/big/sub/", f"{root}/big/sub/alpha.md", *files]
        return [*big, f"{root}/small/", f"{root}/small/beta.md"]

    for path in (f"{tmp_path}/big/sub/alpha.md", f"{tmp_path}/small/beta.md"):
        os.makedirs(os.path.dirname(path))
        open(path, "w").close()
    index_path = write_index(tmp_path, huge_index(str(tmp_path)))
    alpha, beta = f"{tmp_path}/big/sub/alpha.md", f"{tmp_path}/small/beta.md"
    usage = {alpha: (1, 1.0)} if opened else {}  # the store drops paths missing on disk
    texts = ['"alpha"', '"beta"', f'dir: "{tmp_path}/big"', f'in:{tmp_path}/big "alpha"']
    result = run(
        seek, "--query", "\n".join(texts), "--queries", "--fresh", "--index", index_path,
        "--usage", write_usage(tmp_path, usage), check=True,
    )  # fmt: skip
    folders = [f"{tmp_path}/big/"] + ([] if collapsed else [f"{tmp_path}/big/sub/"])
    hits = [line for line in result.stdout.splitlines() if not line.startswith("# ")]
    # in: finds it either way, by a scan here since the index never holds /private
    assert hits == ([alpha] if opened or not collapsed else []) + [beta, *folders, alpha]
    # the watcher (given no usage) ignores a new file in a collapsed folder
    os.makedirs(f"{tmp_path}/watch")
    fake = [f"/usr/bin/seek-fake-{idx}" for idx in range(n_files + 1)]
    watch_index = write_index(Path(f"{tmp_path}/watch"), ["/usr/bin/", *fake])
    expected = [] if n_files == 2000 else ["/usr/bin/true"]
    assert changes(seek, ["/usr/bin/true"], "--index", watch_index) == expected


def test_watch_membership(seek: tuple[str, str], tmp_path: Path) -> None:
    """With an index, only events whose path existence disagrees with the index count."""
    index_paths = ["/usr/bin/", "/usr/bin/true", "/usr/seek-deleted-file"]
    events = [
        "/usr/bin",
        "/usr/bin/true",
        "/usr/bin/env",
        "/usr/seek-deleted-file",
        "/usr/seek-never-indexed",
    ]
    assert changes(seek, events, "--index", write_index(tmp_path, index_paths)) == [
        "/usr/bin/env",
        "/usr/seek-deleted-file",
    ]
