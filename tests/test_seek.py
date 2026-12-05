"""Tests for the Seek file finder (apps/seek), driven through its CLI."""

import json
import os
import plistlib
import random
import shlex
import shutil
import subprocess
import sys
import time
import unicodedata
from pathlib import Path

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

pytestmark = pytest.mark.skipif(
    sys.platform != "darwin" or not shutil.which("swiftc"), reason="Seek needs macOS + swiftc"
)

INDEX_PATHS = [
    "/Applications/1Password.app/",
    "/Users/me/.config/1Password/",
    "/Users/me/Library/Application Support/1Password/",
    "/Users/me/dev/dotfiles/apps/seek/Seek.swift",
    "/Users/me/dev/other/Package.swift",
    "/Users/me/dev/blog/src/routes/posts/blog-banner.svg",
    "/Users/me/Documents/Work/2026 - Acme - Contract.pdf",
    "/Users/me/Documents/notes/contract-old.txt",
    "/Users/me/dev/blog/",
    "/Users/me/dev/blog/package.json",
    "/Users/me/Documents/Über/plan.txt",
]


@pytest.fixture(scope="module")
def seek(tmp_path_factory: pytest.TempPathFactory) -> tuple[str, str]:
    """Compile the Seek CLI once and write a small index file."""
    tmp_dir = tmp_path_factory.mktemp("seek")
    binary = f"{tmp_dir}/Seek"
    subprocess.run(
        ["swiftc", "-O", "-swift-version", "5", "-o", binary, f"{ROOT}/apps/seek/Seek.swift"],
        check=True,
    )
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


def nfd(text: str) -> str:
    """Decompose text to NFD, as HFS+ and some tools store names."""
    return unicodedata.normalize("NFD", text)


@pytest.mark.parametrize(
    ("text", "expected_first"),
    [
        ("seek.swift", "/Users/me/dev/dotfiles/apps/seek/Seek.swift"),
        ("1password", "/Applications/1Password.app/"),  # apps beat hidden/Library config
        ("blog banner", "/Users/me/dev/blog/src/routes/posts/blog-banner.svg"),
        ("ACME CONTRACT", "/Users/me/Documents/Work/2026 - Acme - Contract.pdf"),
        ("blog", "/Users/me/dev/blog/"),  # exact name beats deeper matches
        ("bgbnr", "/Users/me/dev/blog/src/routes/posts/blog-banner.svg"),  # fuzzy subsequence
        ("blog\tbanner\n", "/Users/me/dev/blog/src/routes/posts/blog-banner.svg"),  # pasted
    ],
)
def test_top_result(seek: tuple[str, str], text: str, expected_first: str) -> None:
    """Best match for a query comes first."""
    assert query(seek, text)[0] == expected_first


def test_recency_tiers(seek: tuple[str, str], tmp_path: Path) -> None:
    """Newer beats older across the 1/7/30-day tiers; Library and hidden paths get no boost."""
    days_old = {"aa": 0.5, "bb": 3, "cc": 15, "dd": 60, "Library": 0, ".h": 0}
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
    expected = [paths[name] for name in ("aa", "bb", "cc", "dd", "Library", ".h")]
    assert query(seek, "report", "--limit", "6", index_path=index_path) == expected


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


@pytest.mark.parametrize("text", ["a", "se", "rep no", "xa", "t1", "se .txt", "in:alpha/beta"])
def test_top_k_matches_full_ranking(seek: tuple[str, str], big_index: str, text: str) -> None:
    """Per-chunk top-K heaps plus merge give the same top 5 as ranking every match."""
    top5 = query(seek, text, index_path=big_index)
    assert len(top5) == 5
    assert top5 == query(seek, text, "--limit", "100000", index_path=big_index)[:5]


@pytest.mark.parametrize("limit", ["0", "-1", "abc"])
def test_rejects_bad_limit(seek: tuple[str, str], limit: str) -> None:
    """Non-positive or non-numeric --limit fails with a usage error instead of crashing."""
    assert run(seek, "--query", "a", "--index", seek[1], "--limit", limit).returncode == 2


def test_ui_check_help_and_tab(seek: tuple[str, str]) -> None:
    """Help fits; menu keys spare Settings; Tab moves between folders; Settings stores."""
    result = run(seek, "--ui-check")
    home = os.path.expanduser("~")
    # Tab on ~/b c with ".pdf b -old" typed keeps the filters, not the word that found it
    queries = ["in:~/b\\ c/", "in:~/", f"in:{os.path.dirname(home)}/", "in:/", "in:/"]
    expected = "help fits\n" + "".join(f"{query} .pdf -old \n" for query in queries)
    # ⌘⌫ and ⌘⇧⌫ stay out of the menu (it ignores Shift on Backspace); only ⌘⇧⌫ clears recents
    expected += "menu takes it: false clears: false\nmenu takes it: false clears: true\n"
    expected += "panel actions while hidden: false\n"
    refused = "A shortcut needs ⌘, ⌃ or ⌥."
    expected += (
        f"{refused} Type a shortcut… ⌘Space 256\n"  # plain K: still recording, ⌘Space kept
    )
    expected += " ⌃⇧K ⌃⇧K 4608\n"
    expected += f"{home}/Movies|*.photoslibrary\n"  # trimmed, ~ expanded, blank lines dropped
    expected += (
        "~/Movies/|*.photoslibrary|~/Pictures|/data\n"  # picked folders appended, ~ for home
    )
    assert (result.returncode, result.stdout, result.stderr) == (0, expected, "")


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
def aged_index(tmp_path_factory: pytest.TempPathFactory) -> str:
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
    return write_index(
        tmp_path, [f"{tmp_path}/t/{name}" for name in ("new", "dir/", "week", "big")]
    )


@pytest.mark.parametrize(
    ("index_name", "texts"),
    [
        (
            "big",
            [
                "r",
                "re",
                "rep",
                "re",
                "rep no",
                "rep n",
                "rep",
                "r",
                "",
                "se",
                "SE",
                "se1",
                "s",
                "se12",
            ],
        ),
        ("big", ["t1", "t1 a", "t1", "t12", "t1 a x", "a x", "x"]),
        ("unicode", ["b", "bä", "b", "bär", "BÄR", nfd("bär"), "ü", "üb", "u", "ub"]),
        *[  # every keystroke of a typed query
            ("small", [text[:end] for end in range(len(text) + 1)])
            for text in (
                *("blog banner", "seek.swift", "1Password", "acmct", "blog  b"),
                *("zzz", ".pdf", "blog .json", "in:dev/blog b", "in:/Users/me/dev/blog p"),
                *("blog -banner -.json", "kind:code -in:other", "-kind:doc c"),
            )
        ],
        # filters tightening (narrows) and loosening (rescans)
        (
            "small",
            [
                *("in:dev", "in:dev/blog", "in:dev", "in:dev/blog", "in:dev/blog .json"),
                *("in:dev/blog .json .svg", "in:/Users/me/dev/blog", "in:/Users/me/dev"),
                *(
                    "blog -banner",
                    "blog",
                    "blog -kind:code",
                    "blog -kind:code -in:posts",
                    "blog",
                ),
                *(
                    "in:dev .svg",
                    ".svg",
                    "dir:",
                    "dir: blog",
                    "blog",
                    "file: blog",
                    "dir: blog",
                ),
            ],
        ),
        (
            "aged",
            [
                *("mod:1w", "mod:1w <1k", "mod:2d <1k", "mod:2d", "mod:1w", ">1b", ">1kb"),
                *(">1b", "<1k", "<5b", "<1k", "dir:", "dir: mod:2d", "mod:2d", "mod:12h"),
                *("mod:1y", "mod:1y -week", "mod:1y -week -.x", "mod:1y"),  # dropping excludes
            ],
        ),
    ],
)
def test_narrowing_matches_fresh_search(
    seek: tuple[str, str],
    big_index: str,
    unicode_index: str,
    aged_index: str,
    index_name: str,
    texts: list[str],
) -> None:
    """Typing, backspacing and retyping through narrowing equals fresh searches."""
    index_path = {"big": big_index, "unicode": unicode_index, "aged": aged_index}.get(
        index_name, seek[1]
    )
    fresh = query_sequence(seek, texts, index_path, "--limit", "10", "--fresh")
    assert query_sequence(seek, texts, index_path, "--limit", "10") == fresh
    # --fresh searches like a lone query (here the one after the most narrowing)
    assert fresh[-1][1] == query(seek, texts[-1], "--limit", "10", index_path=index_path)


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
        *[
            (text, None)  # not a calculation, or invalid math: exit 1 without output
            for text in (
                "2026",
                "-5",
                "pi",
                "",
                "=",  # bare numbers and constants are not calculations
                "2026 - Acme",
                "2026-01-15",
                "1.2.3",
                "v1.2",
                "seek.swift",
                "100%",
                "2e",  # file names and dates
                "1/0",
                "0/0",
                "10 % 0",
                "10^999",
                "sqrt(-1)",
                "ln(0)",  # no finite answer
                "5 kg in m",
                "notes in m",
                "5 ft in",
                "ft in m",
                "5 parsecs in m",  # bad conversions
                "(1+2",
                "1+",
                "sqrt 2",
                "foo(2)",  # malformed
            )
        ],
    ],
)
def test_calc(seek: tuple[str, str], text: str, expected: str | None) -> None:
    """Arithmetic and unit conversions print their answer; anything else prints nothing."""
    result = run(seek, "--calc", text)
    assert (result.returncode, result.stdout) == (
        (0, f"{expected}\n") if expected else (1, "")
    )


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        (".pdf", ["/Users/me/Documents/Work/2026 - Acme - Contract.pdf"]),
        (
            ".SVG .json",
            [
                "/Users/me/dev/blog/package.json",
                "/Users/me/dev/blog/src/routes/posts/blog-banner.svg",
            ],
        ),
        (".app", ["/Applications/1Password.app/"]),  # folders have extensions too
        ("dir:blog", ["/Users/me/dev/blog/"]),
        (
            "file: blog",
            [
                "/Users/me/dev/blog/src/routes/posts/blog-banner.svg",
                "/Users/me/dev/blog/package.json",
            ],
        ),
        (
            "in:/users/me/Doc contract",
            [
                "/Users/me/Documents/notes/contract-old.txt",
                "/Users/me/Documents/Work/2026 - Acme - Contract.pdf",
            ],
        ),  # case-insensitive path prefix
        *[
            (
                text,
                [  # folder contents only, never the blog folder itself
                    "/Users/me/dev/blog/package.json",
                    "/Users/me/dev/blog/src/routes/posts/blog-banner.svg",
                ],
            )
            for text in (
                "in:dev/blog",
                "in:/Users/me/dev/blog",
                "in:/Users/me/dev/blog/",
                "in:/Users/me/dev/bl",
            )
        ],
        ("in:dotfiles swift", ["/Users/me/dev/dotfiles/apps/seek/Seek.swift"]),
        (
            "in:dev .swift file:",
            [
                "/Users/me/dev/other/Package.swift",
                "/Users/me/dev/dotfiles/apps/seek/Seek.swift",
            ],
        ),
        (
            ".pdf .txt in:work",
            ["/Users/me/Documents/Work/2026 - Acme - Contract.pdf"],
        ),
        ("in: dir: blog", ["/Users/me/dev/blog/"]),  # a bare in: filters nothing
        (
            "kind:code",
            [
                "/Users/me/dev/blog/package.json",
                "/Users/me/dev/other/Package.swift",
                "/Users/me/dev/dotfiles/apps/seek/Seek.swift",
            ],
        ),
        (
            "kind:doc contract",
            [
                "/Users/me/Documents/notes/contract-old.txt",
                "/Users/me/Documents/Work/2026 - Acme - Contract.pdf",
            ],
        ),
        ("kind:im", ["/Users/me/dev/blog/src/routes/posts/blog-banner.svg"]),  # unique prefix
        *[
            (
                text,  # filter nothing: ambiguous kind, bare -
                [
                    "/Users/me/dev/blog/",
                    "/Users/me/dev/blog/src/routes/posts/blog-banner.svg",
                    "/Users/me/dev/blog/package.json",
                ],
            )
            for text in ("kind:a blog", "blog -", "blog -.")
        ],
        ("blog -banner", ["/Users/me/dev/blog/", "/Users/me/dev/blog/package.json"]),
        *[
            (text, ["/Users/me/Documents/notes/contract-old.txt"])
            for text in ("contract -.pdf", "contract -in:work")
        ],
        (  # an escaped space stays inside the excluded folder, which does not exist
            "contract -in:/users/me/documents/n\\ o",
            [
                "/Users/me/Documents/notes/contract-old.txt",
                "/Users/me/Documents/Work/2026 - Acme - Contract.pdf",
            ],
        ),
        (
            "blog -kind:code",
            ["/Users/me/dev/blog/", "/Users/me/dev/blog/src/routes/posts/blog-banner.svg"],
        ),
        ("-blog .json .svg", []),
        (
            "1password -in:library",
            ["/Applications/1Password.app/", "/Users/me/.config/1Password/"],
        ),
        ("-users", ["/Applications/1Password.app/"]),  # a word anywhere in the path
        *[
            (text, ["/Users/me/Documents/Über/plan.txt"])
            for text in ["in:über", "in:/Users/me/Documents/ÜBER"]
        ],
        *[(text, []) for text in ["zzz", "seek nonexistent", ""]],  # unmatched, empty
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
            ["/x/blog/", "/x/blog.md"],
            "dir:blog",
            ["/x/[blog]/"],
        ),  # filter tokens aren't matched
        (
            ["/x/seekbar.md", "/x/SeekBar.md"],
            "sb",
            ["/x/[S]eek[B]ar.md", "/x/[s]eek[b]ar.md"],
        ),  # camelCase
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
    found = query(seek, text, "--limit", "10", index_path=aged_index)
    assert found == [f"{folder}/t/{name}" for name in expected]  # largest first for sizes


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
        ("  {tmp}/b.txt/ ", "b.txt"),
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
    long_line = "x" * 50 + " the Invoice total " + "y" * 200
    files = {
        "a.txt": "intro\nreinvoice is not a word start\nSee INVOICES for 2026\n",
        "b.md": f"{long_line}\n",
        "c.bin": "invoice\0binary",
        "d.txt": "no match here\n",
    }
    for name, text in files.items():
        with open(f"{tmp_path}/{name}", "w") as file:
            file.write(text)
    with open(f"{tmp_path}/out", "wb") as file:
        file.write(b"".join(f"{tmp_path}/{name}\0".encode() for name in files))
    env["FAKE_MDFIND_OUT"] = f"{tmp_path}/out"
    result = run(
        seek, "--query", "?invoice", "--limit", "10", "--snippets", env=env, check=True
    )
    snippets = {
        os.path.basename(path): snippet
        for path, snippet in (line.split("\t") for line in result.stdout.splitlines())
    }
    start = long_line.index("Invoice") - 30  # 30 characters of context before the match
    assert snippets == {
        "a.txt": "See INVOICES for 2026",
        "b.md": "…" + long_line[start : start + 120],
        "c.bin": "",
        "d.txt": "",
    }


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("ada", "Ada Lovelace\tada@example.com\t+44 20"),
        ("LOVE", "Ada Lovelace\tada@example.com\t+44 20"),
        ("a lo", "Ada Lovelace\tada@example.com\t+44 20"),  # each word starts a name word
        ("jose", "José Ruiz"),  # accents ignored
        ("acme", "José Ruiz"),  # organization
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
            "photo": "/9j/4AAQ",  # base64 thumbnail bytes; the others have none
        },
        {"name": "José Ruiz", "organization": "Acme", "detail": []},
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
    result = content_query(seek, '  ?Invoice 2026-01 a"b', env)
    assert result.returncode == 0, result.stderr
    with open(args_file) as file:
        args = file.read().splitlines()
    words = ["Invoice", "2026", "01", "a", "b"]  # split where Spotlight tokenizes: no escaping
    assert args == ["-0", " && ".join(f'kMDItemTextContent == "{word}*"cdw' for word in words)]
    # newest first, Library last
    expected = ["new.txt", "folder/", "old.pdf", "Library/log.txt"]
    assert result.stdout.splitlines() == [f"{tmp_path}/{name}" for name in expected]
    assert content_query(seek, "?Invoice", env, limit="2").stdout.splitlines() == [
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
    result = content_query(seek, "?invoice", env)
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
    ("/Users/me/Library/Application Support/x", False),  # macOS churns Library constantly
    ("/Library/Preferences/x.plist", False),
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
]


def test_watch_filter(seek: tuple[str, str]) -> None:
    """Live index ignores events under index.sh's excludes."""
    paths = [path for path, _ in WATCH_CASES]
    assert changes(seek, paths) == [path for path, counts in WATCH_CASES if counts]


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


def test_watch_filter_mirrors_index_sh(seek: tuple[str, str]) -> None:
    """Every exclude in index.sh also silences the live watcher (guards against drift)."""
    with open(f"{ROOT}/apps/seek/index.sh") as file:
        body = file.read().split("excludes=(", 1)[1].split(")", 1)[0]
    excludes = [
        word for line in body.splitlines() for word in shlex.split(line, comments=True)
    ]
    assert len(excludes) > 20
    paths = []
    for exclude in excludes:
        pattern = exclude.removeprefix("**/").replace("*", "X")
        paths.append(
            f"{pattern}/child" if pattern.startswith("/") else f"/Users/me/{pattern}/child"
        )
    assert changes(seek, paths) == []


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
