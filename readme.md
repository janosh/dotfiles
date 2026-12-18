# dotfiles

My macOS setup: a one-command bootstrap for a fresh Mac, shell, git and terminal config, global rules and skills for coding agents, a Spotlight replacement app, and media utilities.

## Bootstrap

From a fresh Mac or an existing checkout:

```sh
zsh -c "$(curl -fsSL 'https://raw.githubusercontent.com/janosh/dotfiles/main/setup/main.sh')"
```

It clones into `~/dev/dotfiles` (or updates the clone), then installs Homebrew and the [Brewfile](Brewfile), signs in to `gh`, symlinks the dotfiles, links agent rules and skills, adds login items, and applies macOS defaults (UI, trackpad, text replacements, file associations). Errors are logged to `~/Desktop/install_errors.log`. Manual steps, e.g. for iCloud "Desktop & Documents" sync, are in [setup/notes.md](setup/notes.md).

## Contents

```text
.
├── setup/        # bootstrap: numbered scripts define functions, main.sh runs them in order
├── dotfiles/     # .zshrc, .bashrc + shared aliases, git config, Rio terminal, Zed editor, Codebook spelling dictionary, text replacements
├── agents/       # AGENTS.md (global agent rules, linked to ~/dev/AGENTS.md) and skills for Claude Code and Codex
├── apps/seek/    # Swift launcher and CLI for file search, contacts, calculations, SSH and Brave authentication
├── scripts/      # video compression (HEVC, keeps all metadata), screenshot compression, git line stats, Typst hooks
└── tests/        # pytest suite for shell config, Seek and scripts, run by prek in CI
```

To run only part of the setup, source the scripts and call their functions (`DOTFILES_DIR` locates the repo):

```sh
export DOTFILES_DIR=~/dev/dotfiles
source setup/1-setup.sh && source setup/2-apps.sh
ask_details && brew_install
```

Seek installs separately with `zsh apps/seek/install.sh`. In its panel, ⌘/ lists every filter and key. Use ⌘, or edit the private `~/.config/seek/config.json` to change the shortcut, editor, index exclusions and SSH targets.

[Seek authentication](apps/seek/readme.md) supports SSH masters, certificate renewal and Touch ID–approved code suggestions beside paired login fields in Brave. Run `seek ssh --help` to list the configured profiles or `seek ssh status --json` to check access.

`.pre-commit-hooks.yaml` shares two prek hooks with Typst repos: `typstyle` formats with a pinned, SHA-256-verified release binary and `typst-compile` fails on files that don't compile. Add them under `repo = "https://github.com/janosh/dotfiles"` with `hooks = [{ id = "typstyle" }, { id = "typst-compile" }]`.
