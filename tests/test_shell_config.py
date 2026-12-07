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


TERMINAL_ICON = "/System/Applications/Utilities/Terminal.app/Contents/Resources/Terminal.icns"


@pytest.mark.skipif(not os.path.isfile(TERMINAL_ICON), reason="macOS Terminal icon needed")
@pytest.mark.parametrize("shell", ["/bin/bash", "/bin/zsh"])
def test_set_app_icon(tmp_path: Path, shell: str) -> None:
    """An app gets a Finder custom icon; a missing icon file fails loudly."""
    app_path = f"{tmp_path}/Demo.app"
    os.makedirs(f"{app_path}/Contents")
    source = f"source {ROOT}/setup/3-config.sh && set_app_icon"

    subprocess.run([shell, "-c", f"{source} {TERMINAL_ICON} {app_path}"], check=True)
    assert os.path.getsize(f"{app_path}/Icon\r/..namedfork/rsrc") > 0  # icon data

    missing = subprocess.run(
        [shell, "-c", f"{source} {tmp_path}/missing.icns {app_path}"],
        capture_output=True,
        check=False,
    )
    assert missing.returncode != 0
    assert b"no image at" in missing.stderr


def test_link_dotfiles(tmp_path: Path) -> None:
    """Link each dotfile to its repo file; Zed and Codebook configs parse."""
    subprocess.run(
        ["/bin/zsh", "-c", f"source {ROOT}/setup/3-config.sh && link_dotfiles"],
        env={**os.environ, "HOME": str(tmp_path), "DOTFILES_DIR": ROOT},
        check=True,
    )
    links = {
        os.path.relpath(f"{dir_path}/{name}", tmp_path): os.readlink(f"{dir_path}/{name}")
        for dir_path, _, names in os.walk(tmp_path)
        for name in names
    }
    assert links == {
        ".zshrc": f"{ROOT}/dotfiles/.zshrc",
        ".gitconfig": f"{ROOT}/dotfiles/git/config",
        ".config/git/ignore": f"{ROOT}/dotfiles/git/global-ignore",
        ".config/git/attributes": f"{ROOT}/dotfiles/git/global-attributes",
        ".config/rio/config.toml": f"{ROOT}/dotfiles/rio/config.toml",
        ".config/zed/settings.json": f"{ROOT}/dotfiles/zed/settings.json",
        ".config/codebook/codebook.toml": f"{ROOT}/dotfiles/codebook/codebook.toml",
    }
    assert all(os.path.isfile(target) for target in links.values())
    with open(f"{tmp_path}/.config/zed/settings.json", encoding="utf-8") as settings_file:
        python = json.load(settings_file)["languages"]["Python"]
    # a user list replaces Zed's default instead of merging, and "..." would add every other
    # Python server (pyright, pylsp, pyrefly), so codebook must be listed explicitly
    assert python["language_servers"] == ["ty", "ruff", "codebook"]
    with open(f"{tmp_path}/.config/codebook/codebook.toml", "rb") as codebook_file:
        assert "Grüneisen" in tomllib.load(codebook_file)["words"]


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


@pytest.mark.skipif(sys.platform != "darwin", reason="LaunchServices is macOS-only")
@pytest.mark.parametrize("shell", ["/bin/bash", "/bin/zsh"])
def test_set_file_associations(shell: str) -> None:
    """Pairs set the live default handler; an odd argument count fails loudly."""
    source = f"source {ROOT}/setup/3-config.sh && set_file_associations"
    # Re-assert the handler setup already configures, so the test changes no real state.
    pair = "net.daringfireball.markdown dev.zed.Zed"
    subprocess.run([shell, "-c", f"{source} {pair}"], check=True)
    read_handler = (
        "ObjC.castRefToObject($.LSCopyDefaultRoleHandlerForContentType("
        '$("net.daringfireball.markdown"), $.kLSRolesAll)).js'
    )
    js_args = ["-l", "JavaScript", "-e", 'ObjC.import("CoreServices")', "-e", read_handler]
    handler = subprocess.run(
        ["/usr/bin/osascript", *js_args], capture_output=True, text=True, check=True
    ).stdout.strip()
    assert handler.lower() == "dev.zed.zed"

    odd = subprocess.run(
        [shell, "-c", f"{source} public.html"], capture_output=True, text=True, check=False
    )
    assert odd.returncode != 0
    assert "expected content-type/bundle-id pairs" in odd.stderr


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
