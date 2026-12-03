"""Tests for shell and macOS configuration."""

import base64
import json
import os
import plistlib
import runpy
import sqlite3
import subprocess
import sys
import tomllib
from datetime import datetime
from pathlib import Path

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


@pytest.mark.parametrize(
    ("rel_path", "setting"),
    [
        # Readline variables need `bind`; bare `set` only overwrites positional args.
        ("dotfiles/.bashrc", "bind 'set show-all-if-ambiguous on'"),
        ("setup/3-config.sh", "socketfilterfw --setglobalstate on"),
        ("setup/system-settings.sh", "FileVault is On"),
    ],
)
def test_expected_config_setting(rel_path: str, setting: str) -> None:
    """Keep important shell and macOS defaults in setup."""
    config_path = f"{ROOT}/{rel_path}"
    with open(config_path, encoding="utf-8") as config_file:
        assert setting in config_file.read()


def test_text_replacements(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Decode private values, retire shortcuts, and preserve unrelated local settings."""
    with open(f"{ROOT}/setup/3-config.sh", encoding="utf-8") as source_file:
        script = source_file.read().split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]
    script_path = tmp_path / "sync.py"
    script_path.write_text(script)
    config_path = tmp_path / "replacements.json"
    expected = {"local": "untouched", "ustel": "+1 202 555 0123", "hello": "Hello\nworld"}
    config = {"oldtel": None, "ustel": expected["ustel"], "hello": expected["hello"]}
    encoded = {
        key: value and base64.b64encode(value.encode()).decode()
        for key, value in config.items()
    }
    config_path.write_text(json.dumps(encoded))
    database_dir = tmp_path / "Library/KeyboardServices"
    database_dir.mkdir(parents=True)
    database_path = database_dir / "TextReplacements.db"
    with sqlite3.connect(database_path) as connection:
        connection.executescript("""
            CREATE TABLE ZTEXTREPLACEMENTENTRY (
                Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
                ZNEEDSSAVETOCLOUD INTEGER, ZWASDELETED INTEGER, ZTIMESTAMP REAL,
                ZPHRASE TEXT, ZSHORTCUT TEXT, ZUNIQUENAME TEXT, ZREMOTERECORDINFO BLOB
            );
            CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_MAX INTEGER);
            INSERT INTO Z_PRIMARYKEY VALUES (1, 10);
            INSERT INTO ZTEXTREPLACEMENTENTRY VALUES
                (1, 1, 1, 0, 0, 0, 'retired', 'oldtel', 'old-id', NULL),
                (2, 1, 1, 0, 0, 0, 'untouched', 'local', 'local-id', NULL),
                (3, 1, 1, 0, 0, 0, 'previous', 'ustel', 'us-id', NULL);
        """)
    settings = {
        "KeyRepeat": 2,
        "NSLinguisticDataAssetsRequestTime": datetime.fromisoformat(
            "2026-01-02T03:04:05.123456"
        ),
        "NSUserDictionaryReplacementItems": [
            {"on": 1, "replace": "oldtel", "with": "retired"},
            {"on": 1, "replace": "local", "with": "untouched"},
        ],
    }

    service_commands: list[list[str]] = []

    def run_command(command: list[str], **_kwargs: object) -> subprocess.CompletedProcess:
        """Capture imported preferences and suppress the service restart."""
        if command[:3] == ["defaults", "export", "-g"]:
            assert command[3] != "-"  # XML stdout export discards timestamp precision.
            with open(command[3], "wb") as plist_file:
                plistlib.dump(settings, plist_file, fmt=plistlib.FMT_BINARY)
        elif command[0] == "defaults":
            assert command[:3] == ["defaults", "import", "-g"]
            with open(command[3], "rb") as plist_file:
                settings.clear()
                settings.update(plistlib.load(plist_file))
        else:
            service_commands.append(command)
        return subprocess.CompletedProcess(command, 0)

    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setattr(sys, "argv", [str(script_path), str(config_path)])
    monkeypatch.setattr(subprocess, "run", run_command)
    original_key_repeat = settings["KeyRepeat"]
    original_timestamp = settings["NSLinguisticDataAssetsRequestTime"]
    for _ in range(2):
        service_commands.clear()
        runpy.run_path(str(script_path))
        assert service_commands == [
            ["killall", "keyboardservicesd"],
            ["launchctl", "start", "com.apple.keyboardservicesd"],
            ["pkill", "-TERM", "-u", str(os.getuid()), "-x", "cfprefsd"],
        ]
        assert settings["KeyRepeat"] == original_key_repeat
        assert settings["NSLinguisticDataAssetsRequestTime"] == original_timestamp
        assert {
            entry["replace"]: entry["with"]
            for entry in settings["NSUserDictionaryReplacementItems"]
        } == expected
        with sqlite3.connect(database_path) as connection:
            active = connection.execute(
                "SELECT ZSHORTCUT, ZPHRASE FROM ZTEXTREPLACEMENTENTRY WHERE ZWASDELETED = 0"
            ).fetchall()
            assert sorted(active) == sorted(expected.items())  # also rejects duplicates
            # Z_OPT 2: the rerun must not bump (and re-sync) an existing tombstone.
            assert connection.execute(
                "SELECT ZWASDELETED, ZNEEDSSAVETOCLOUD, Z_OPT, ZUNIQUENAME "
                "FROM ZTEXTREPLACEMENTENTRY WHERE ZSHORTCUT = 'oldtel'"
            ).fetchone() == (1, 1, 2, "old-id")


def test_grcl(tmp_path: Path) -> None:
    """Gone, merged and pr/* branches go with clean worktrees; dirty/current/ahead stay."""
    zshrc_path = f"{ROOT}/dotfiles/.zshrc"
    script = f"""
    git init -q --bare origin.git && git clone -q origin.git repo 2>/dev/null && cd repo
    git symbolic-ref HEAD refs/heads/master  # independent of init.defaultBranch
    git commit -q --allow-empty -m init && git push -q origin HEAD:main 2>/dev/null
    for branch in gone-clean gone-dirty gone-here; do
      git branch $branch && git push -q -u origin $branch 2>/dev/null
      git worktree add -q ../wt-$branch $branch
      git push -q origin --delete $branch 2>/dev/null
    done
    touch ../wt-gone-dirty/untracked
    echo '*.env' >> .git/info/exclude && touch ../wt-gone-clean/secret.env
    pr_head=$(git rev-parse HEAD)
    git branch merged && git branch pr/1
    git branch merged-ahead $(git commit-tree -p $pr_head -m extra HEAD^{{tree}})
    source <(sed -n '/^grcl()/,$p' {zshrc_path})
    # `gh pr list --state merged --head <branch>`: both merged branches' PRs ended at pr_head.
    gh() {{ [[ $6 == merged* ]] && echo $pr_head || :; }}
    cd ../wt-gone-here && grcl
    git branch --format='%(refname:short)'
    """
    env = {
        **os.environ,
        "GIT_CONFIG_GLOBAL": "/dev/null",
        **{
            f"GIT_{role}_{key}": val
            for role in ("AUTHOR", "COMMITTER")
            for key, val in (("NAME", "test"), ("EMAIL", "test@example.com"))
        },
    }
    proc = subprocess.run(
        ["/bin/zsh", "-fc", script],
        cwd=tmp_path,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0, proc.stderr
    assert "Unable to read current working directory" not in proc.stderr
    # master's upstream never existed on origin, so it counts as gone but is the main checkout.
    branches = ["gone-dirty", "gone-here", "master", "merged-ahead"]
    assert proc.stdout.splitlines()[-4:] == branches
    assert "Kept gone-here: checked out in" in proc.stdout
    assert "Kept merged-ahead: its tip is not part of its merged PR's head" in proc.stdout
    assert "wt-gone-clean:\n  secret.env\n" in proc.stdout  # listed before removal
    assert not os.path.isdir(f"{tmp_path}/wt-gone-clean")
    assert os.path.isdir(f"{tmp_path}/wt-gone-here")
    assert os.path.isdir(f"{tmp_path}/wt-gone-dirty")


def test_rio_config() -> None:
    """Rio starts in an absolute ~/dev and maps the Command/Option line-editing keys."""
    with open(f"{ROOT}/dotfiles/rio/config.toml", "rb") as toml_file:
        config = tomllib.load(toml_file)

    # Rio doesn't expand ~ in working-dir: with "~/dev" its window started no shell
    assert os.path.isabs(config["working-dir"])
    assert os.path.basename(config["working-dir"]) == "dev"
    assert config["option-as-alt"] == "both"
    assert config["confirm-before-quit"] is False
    bindings = {
        (bind["key"], bind["with"]): bind["esc"] for bind in config["bindings"]["keys"]
    }
    assert bindings == {
        ("left", "super"): "\x01",
        ("right", "super"): "\x05",
        ("back", "super"): "\x15",
        ("z", "alt"): "\x1f",
    }


@pytest.mark.parametrize("shell", ["/bin/bash", "/bin/zsh"])
def test_set_file_associations_replaces_handlers(tmp_path: Path, shell: str) -> None:
    """Reruns leave one handler per content type and keep unrelated handlers."""
    plist_path = f"{tmp_path}/launchservices.plist"
    url_handler = {"LSHandlerURLScheme": "mailto", "LSHandlerRoleAll": "com.apple.mail"}
    stale = {"LSHandlerContentType": "public.html", "LSHandlerRoleAll": "com.apple.safari"}
    with open(plist_path, "wb") as plist_file:
        plistlib.dump({"LSHandlers": [url_handler, stale], "other": 1}, plist_file)

    pairs = "public.html com.brave.Browser public.plain-text com.microsoft.VSCode"
    command = f"source {ROOT}/setup/3-config.sh && set_file_associations {plist_path} {pairs}"
    for _ in range(2):  # idempotent: a rerun replaces rather than appends
        subprocess.run([shell, "-c", command], check=True)
    with open(plist_path, "rb") as plist_file:
        result = plistlib.load(plist_file)

    assert result == {
        "LSHandlers": [
            url_handler,
            {"LSHandlerContentType": "public.html", "LSHandlerRoleAll": "com.brave.Browser"},
            {
                "LSHandlerContentType": "public.plain-text",
                "LSHandlerRoleAll": "com.microsoft.VSCode",
            },
        ],
        "other": 1,
    }


@pytest.mark.parametrize("shell", ["/bin/bash", "/bin/zsh"])
def test_configure_agents(tmp_path: Path, shell: str) -> None:
    """Link AGENTS.md and skills for Codex and Claude; prune only renamed-skill links."""
    dotfiles_dir = f"{tmp_path}/dev/dotfiles"
    os.makedirs(f"{dotfiles_dir}/agents/skills/new-name")
    open(f"{dotfiles_dir}/agents/AGENTS.md", "w").close()
    skills_dir = f"{tmp_path}/.claude/skills"
    os.makedirs(skills_dir)
    os.symlink(f"{dotfiles_dir}/agents/skills/old-name", f"{skills_dir}/old-name")
    os.symlink("/nonexistent/other-skill", f"{skills_dir}/other-skill")

    setup_script = f"{ROOT}/setup/3-config.sh"
    subprocess.run(
        [shell, "-c", f"source {setup_script} && configure_agents"],
        env={**os.environ, "HOME": str(tmp_path), "DOTFILES_DIR": dotfiles_dir},
        check=True,
    )
    agents_md = f"{dotfiles_dir}/agents/AGENTS.md"
    assert os.readlink(f"{tmp_path}/.codex/AGENTS.md") == agents_md
    assert os.readlink(f"{tmp_path}/dev/AGENTS.md") == agents_md
    assert sorted(os.listdir(skills_dir)) == ["new-name", "other-skill"]
    for linked_dir in (skills_dir, f"{tmp_path}/.agents/skills"):
        new_skill = f"{dotfiles_dir}/agents/skills/new-name"
        assert os.readlink(f"{linked_dir}/new-name") == new_skill
