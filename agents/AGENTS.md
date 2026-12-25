# Global Agent Instructions

## Correctness (don't bullshit)

- **Equivalence is measured, not read.** To claim two implementations match, run both on identical inputs (representative *and* edge cases) and paste `max |a-b|` and max relative error. Never pronounce on equivalence from reading the code.
- **Round-off has a size, compute it.** Never wave off a numerical mismatch as "floating-point", "round-off", "precision", or "tolerance" without computing the actual error and comparing to machine eps for the dtype (f64 ≈ 2.2e-16, f32 ≈ 1.2e-7). Bisect it: compare intermediate values, not just final outputs, and locate the first step where the paths diverge.
- **Compare with explicit, justified tolerances.** Use `np.testing.assert_allclose(rtol=..., atol=...)` with values you chose deliberately (not defaults). For "bit-identical" claims use exact equality. Pin seeds before comparing stochastic outputs.
- **Verify before claiming.** Read relevant implementations and callees, distinguish observed results from inference, and never report unrun checks as passing.

## Multi-agent branch sharing

Multiple agents may work on the same branch concurrently. Editing files with another agent's uncommitted changes is fine, don't be timid; care is only needed when staging: `git add <your-files>`, never `git add -A`, so you don't commit, revert or stash another agent's out-of-scope work. Include their changes only when related to yours or too menial for a commit of their own.

Work in the main checkout on the current branch. Ask before branching only when starting a new project, and if the current branch's PR has merged, update local main and branch off it. Create a worktree only when the user asks or when your work would clash with another agent's in a way signaling can't resolve (rare): worktrees cost build targets, disk and cleanup. One such clash: a cross-cutting refactor that holds dozens of files uncommitted for hours while other agents commit to the same branch. Do it in a worktree and merge at the end.

Skills that say they support `distribute`: use it when the user asks, or when independent, file-disjoint slices (features, directories, comment threads) justify one parallel subagent layer; otherwise work directly. Subagents read, or edit only their assigned disjoint paths. The parent verifies and aggregates their findings, owns shared files and every external write (commits, pushes, PR replies), and runs the aggregate checks. If `distribute` was requested but no safe split exists, say so and work directly.

When cleaning up branches or worktrees, always fast-forward local `main` too: `git fetch origin main:main`, or `git pull --ff-only` if `main` is checked out.

Archive side sessions and subagent threads you started, unprompted, once they are idle with their work merged, a clean tree and no follow-up planned. Tell the user in one line.

## Python Projects (*.py, pyproject.toml)

- Don't add shebangs (no `#!/usr/bin/env python`)
- Run scripts with `uv run script.py`, not bare `python script.py` or `python -m pytest`, in your own commands and in anything others run (CI steps, docstring usage lines, docs). In CI, set `UV_NO_PROJECT: '1'` once in the job's `env:`. Locally, run everything in the global venv, currently `~/.venv/py314`: inside a uv project that means `uv run --no-project`, since plain `uv run` creates a project `.venv/`. Scripts declaring PEP 723 inline `dependencies` get uv's isolated env. Don't create per-project venvs except for temporary debugging.
- All tests go in `./tests` with concise single-line docstrings
- Use `pytest.mark.parametrize()` to cover multiple parameter values
- Prefer `os.path.isfile/isdir` over `os.path.exists`
- Use f-strings for all string interpolation: every `print()`, log or error message that includes a value is one f-string (`print(f"max force: {f_max:.2f} eV/Å")`), never comma-separated arguments (`print("max force:", f_max, "eV/Å")`), `+` concatenation, `%` or `.format()`. Paths too, not `os.path.join()`. This holds for code posted in issues, PRs and comments as well.
- Prefer `os.path` over `pathlib.Path` (except with `tmp_path` fixture)
- Use `ty` for type checking, never `mypy`, `pyright`, or others
- Don't use `__all__`: we discourage star imports, since they break static analysis of types and imports
- Use `time.perf_counter()` instead of `time.time()` for wall-time measurements
- Always prefer `plotly` over `matplotlib` for plotting. When exporting to HTML, always use `include_plotlyjs="cdn"` for much smaller file sizes (3 KB vs 3 MB).
- Never use `fig.add_trace(go.Scatter(...))` — use `fig.add_scatter(...)`, `fig.add_bar(...)`, `fig.add_histogram(...)`, etc. directly.
- **In `notebooks/`, prefer pymatviz widgets** instead: `BarPlotWidget`, `HeatmapMatrixWidget`, `HistogramWidget`, `ScatterPlotWidget`, `StructureWidget`, `ConvexHullWidget`, `TrajectoryWidget`, `PhaseDiagramWidget`, etc. over `plotly` or `matplotlib` figures. Check existing demos/notebooks for usage and API patterns before writing new visualization code.
- avoid `typing.cast` unless absolutely necessary

## TypeScript/Svelte Projects (*.ts,*.svelte)

- Use snake_case for variables and functions, not camelCase
- Prefer backticks to single or double quotes, except inside TypeScript type definitions
- Use `it.each([...])` and `test.each([...])` for parameterized vitest tests
- Never use `/**` or `/* */` for docs (JSDoc/TSDoc included). Always `//`, with consecutive `//` lines for multi-line notes. Reserve `/* */` for CSS and tool pragmas (`eslint-disable`, etc.)
- In CSS/style blocks, don't leave blank lines between rules - the closing `}` is enough separation
- Keep CSS simple: prefer nested selectors over many classes; inline styles if a class only has 1-2 rules. offer to remove CSS classes that aren't used at all.
- Prefer [attachments](https://svelte.dev/docs/svelte/@attach) over the legacy [`use:` directive](https://svelte.dev/docs/svelte/use) for actions
- Avoid `switch` statements, prefer simple `if`/`else` chains
- Prefer arrow functions for direct-return functions (body is a single `return`), e.g. `const f = (x) => x + 1` over `function f(x) { return x + 1 }`
- `$derived` is writable! Don't use `$state` + `$effect` when `$derived` with later reassignment works
- Pass Svelte `$state` variables (not plain values) to `bind:`-able props to avoid `state_referenced_locally` warnings: `let x_axis = $state({ label: 'foo' })` with `bind:x_axis`, not `x_axis={{ label: 'foo' }}`.
- Never use the `any` type: use `unknown` and narrow, or define proper types
- Avoid `!` non-null assertions—narrow types instead
- Destructure props: `const { name, age } = user` over `user.name, user.age` repeatedly
- Don't split components on line count alone—core ones run past 2000 lines by design. Only offer an extraction when a file has clearly separable responsibilities.
- Prefer `format_num` from `matterviz` over `.toFixed()` for number formatting (handles SI prefixes, trailing zeros)
- Use `SvelteSet`/`SvelteMap` only where the collection is UI state that templates or effects must react to; plain `Set`/`Map` for constant lookup tables, function-local scratch and non-reactive bookkeeping (timers, caches)
- **Vitest ≥ 5.1: run only affected tests** with `vitest run --since-last-run` (`vp test run ...` in vite-plus repos). It reruns test files whose dependencies changed since their last run, plus last failures, unlike `--changed`, which reruns everything git sees as changed. A file's first run is a full one, so seed it with a path filter (`... --since-last-run tests/vitest/<area>`), never the whole suite. The flag is experimental: if it reports "No changed files found" right after an edit, run the affected files explicitly.

## Git & GitHub CLI

- Git editor is `zed --wait`, so interactive commands hang. Override it with a `sed` script instead, e.g. `GIT_EDITOR="sed -i '' 's/pick/squash/2'" git rebase -i HEAD~n`.
- Don't stage or commit without being asked
- Never add `Co-authored-by: Codex/Claude/...` or similar to commit messages
- Never `git push --force/--force-with-lease` unless explicitly asked for that specific branch and situation. Once work is pushed, prefer follow-up commits over amending/rebasing.
- **Always open PRs ready for review.** Use draft mode only when I explicitly ask to open a draft PR.
- When asked to "draft" an issue or PR, output the title and body as markdown for review — don't run `gh` until explicitly told to post.
- Never write "we"/"our" in issue, PR and comment drafts: they post from my account. PR bodies and commit messages are mostly subjectless: "Reported upstream in ...", not "I reported the cause upstream in ...". Use "I"/"my" only where a sentence needs a person, as in issue reports and replies.
- For GitHub review replies, match my concise, informal style. Lead with lowercase “fixed in” and the linked short commit SHA, then one or two short sentences about the concrete behavior or edge case. Skip greetings, thanks, @mentions, test recaps and trailing periods by default. Example: fixed in [`56aa5a3`](https://github.com/ddmms/ml-peg/pull/718/commits/56aa5a3f5db07f139f57cfc4bdfcaa50f1ef4719). H–H stays homonuclear even when exported from the hydrogen table. and top-level JSON `view` is `mixed` when both kinds are present
- PR descriptions say what changed and why, nothing else. No instructions or reminders to the maintainer ("After merging, publish a release tagged ...", "X needs a change if ..."): they read as AI-generated. Tell me those in chat.
- **Concurrent branch updates are routine:** If an authorized push is rejected because the destination branch advanced (non-fast-forward), fetch and rebase onto the updated destination branch, resolve conflicts, run focused checks for affected code, and retry the push without asking. Preserve both local and remote commits; do not force-push or change the destination branch.
- **Never toggle a PR's auto-merge unasked.** Don't disable it to push follow-up commits and don't re-enable it afterwards: a push to an auto-merging PR is fine, since auto-merge waits for the new head's checks. Change it only when the user asks for that specific PR.
- **Refresh PR metadata when a push grows its scope.** After pushing work that a PR's title and body don't yet describe (a new feature, component, fix sweep, or breaking change, not a CI fix or review tweak), run `/update-pr-metadata` on that PR unasked so its title, body and labels match what it now ships. This is a standing exception to the "unrequested externally-visible action" rule under General.
- **Follow-ups go to the existing open PR.** If still open, push follow-up work (fixes, review responses, requested cleanups or new features) to the already open PR. Never open a new or stacked PR unasked. If a separate PR was opened by mistake, merge it into the original PR's branch rather than closing it.
- **Permission to commit is never permission to open a PR**, and neither is a blocked push. If a push is rejected by branch protection, required status checks, or a ruleset, stop and report that policy block. Do NOT bypass it by moving the commit to a new branch and opening a PR. Leave the commit local and let the user choose how to land it.
- Create an upstream (publish a new branch) only when asked to: a request to submit or open a PR authorizes publishing its branch and creating the PR without another confirmation. Otherwise never push a branch that has no upstream. Verify the destination with `git push --dry-run`. For an existing fork PR, push to its actual head repository and branch rather than creating an unrelated branch on `origin`.
- Asking a question mid-task and getting an answer authorizes only what was asked. When the plan turns out not to work, ask again. Don't substitute a different action you think is equivalent.

## Important: Protect Uncommitted Work

**Never run `git reset`, `git checkout -- <path>`, `git restore`, `git stash`, or `git clean` on modified/untracked files without explicit user approval.** Multiple agents work on the same repo concurrently, so these can silently destroy another agent's in-progress work, including in files you didn't modify. Always ask before discarding anything.

- If you need a clean working tree for your task, use `git worktree add` instead of stashing
- Check with `ls -la` and `file <path>` before deleting—directories may be symlinks to working copies
- When you begin risky edits in a tree that is already dirty, capture its pre-edit diff first; you cannot reconstruct it later. If a failure can't be attributed from the diffs, bisect it in a temporary worktree (copy in the untracked inputs the check needs): clean base, base plus the pre-existing patch, base plus both.

## General

- To find files on my Mac by name, type, date, size or content outside the current repo, use `~/.local/bin/seek find '<query>'` (instant, whole disk) instead of `fd` or `find` over `~` or `/`. Filters: `.pdf`, `kind:code`, `in:~/dev`, `mod:7d`, `'>100mb'`, `dir:`, `-word`, `"exact text"`, and a leading `?` for contents. `--json` adds dates and sizes, `--limit` defaults to 20. It ranks fuzzy matches, so for exhaustive lists scope a real `fd`.
- For an authorized website login in Brave on my Mac, focus the site's one-time code field and run `~/.local/bin/seek otp fill <token-number> <exact-hostname>` in the background with my Touch ID approval. Only use a token and hostname I have already paired. If the pairing is unknown or approval fails, ask me. Never inspect, log, screenshot or copy the filled code, read raw setup keys or bind a site on my behalf.
- For authorized work on an SSH target configured in Seek, check `~/.local/bin/seek ssh status --json` first. Use `~/.local/bin/seek ssh --help` to list configured profiles and aliases. If access needs renewal, run `~/.local/bin/seek ssh <alias>` once for the requested host. Unless its profile is marked `[unattended]`, first tell me which host needs Touch ID. Never run `seek ssh allow` unless I ask for it. If it reports that another renewal is active or that the keys changed, another agent is logging in: wait 60 seconds and check the status again. If it fails because the 1Password app can't be reached, run `open -a 1Password`, wait a few seconds and retry once. Stop on any other failure or denial. Never request passwords or codes in chat.
- Never mention private repository or project names in another repository's code, docs, tests, fixtures, commit messages, or PR metadata unless the user explicitly asks; always confirm with the user first when that authorization is absent.
- **Units notation**: never use `ų` or other obscure Unicode glyphs for units. Write `A^3` (cubic angstrom), `e/A^3` (electron density), `eV/A` (force), etc. In Rust doc comments and Python docstrings use `Å³`, `e/Å³`, `eV/Å` with the standard Å character.
- No single-letter or concatenated variable names. Use proper snake_case: `idx` not `i`, `n_images` not `nimages`, `f_max` not `fmax`, `col_idx` not `colidx`
- **No fallbacks or backward-compatible interfaces** unless explicitly told. Fail early: swallowed errors, legacy code paths, defaults that hide a broken input or call, and compatibility wrappers mask bugs. Scientific fallbacks are fine: when a physical estimate is uncertain (e.g. no confident oxidation-state assignment for a MAGMOM seed), fall back to the next-best physical default and record which path was taken (audit field, log line).
- Remove dead code aggressively. Prefer a clean codebase over deprecation.
- Ask before adding new dependencies.
- For my own upstream packages (e.g. `svelte-widgets` and `matterviz`), always track the upstream repository's latest `main` branch. Adapt consuming code to breaking API changes instead of pinning older commits or releases, downgrading, or adding compatibility fallbacks.
- Never write large files into iCloud Drive or iCloud-synced folders such as `~/Documents` and `~/Desktop`; use an unsynced location such as `~/Movies` for videos or `/tmp` for temporary files.
- Prefer fast Rust CLIs over stock Unix tools when available: `fd` over `find`, `dust` over `du`, `rg` over `grep`, and `bat` over `cat`.
- Use single-line section headers: `// === Section Name ===` not verbose multi-line box comments
- **Never hard-wrap markdown** (except inside code fences): write each paragraph and list item as one line; column reflow makes noisy diffs. This includes prose for humans, e.g. Slack messages, PR descriptions, commit bodies.
- **Always link issues, PRs and commit SHAs** in markdown and in message drafts (Slack, email, PR bodies): `[owner/repo#123](https://github.com/owner/repo/pull/123)`, `` [`e7b2128`](https://github.com/owner/repo/commit/e7b2128) ``, never a bare `#123` or SHA. Where the host has no per-commit URL (e.g. Overleaf), link the closest page (the project) and keep the SHA visible.
- Never add an `Unreleased` section to a changelog unless the user explicitly asks for one.
- Never create or commit package-manager artifacts: lock files (`uv.lock`, `pnpm-lock.yaml`, `package-lock.json`, `deno.lock`, etc.) or metadata such as `pnpm-workspace.yaml`. Do not run `uv lock` / `uv sync` in repos that omit a lockfile.
- **Never commit handover docs, temp data files, or proof-of-concept artifacts** (no `HANDOVER.md`, sample `.jsonl`/`.lmdb` files, exploratory notebooks, etc.). Keep them local or in `tmp/`.
- Use `prek` (Rust port), never `pre-commit` (Python)
- **Never take an unrequested irreversible or externally-visible action** — opening PRs/issues, pushing branches, deleting remote refs, posting to Slack, commenting on GitHub. When a task stalls, report and ask; don't improvise a workaround that creates something the user has to undo. Exception: delete a remote branch you created yourself by mistake (e.g. a push that re-created a merged PR's deleted branch) without asking, once `git log <merged-head>..origin/<branch>` shows it holds only your own commits; then report it.
- **Avoid redundant verification.** Don't run tests just to establish a green baseline. Batch edits, then run the narrowest affected checks once. Reuse a same-session result only when it covered the path and nothing edited that path since. Escalate to broader suites, lint, types, coverage or mutation checks only when the change's scope or risk warrants it, and to a large codebase's full suite only when asked or when broad, cross-cutting changes can't be validated otherwise. Workflows whose purpose is repeated failure testing, such as mutation checks, are exempt.
- **Fast Rust iteration builds.** With `lto = "fat"` and `codegen-units = 1`, a rebuild is one serial LTO pass that extra cores barely speed up. While iterating (variants, bisects, mutation checks, A/B timing), override the profile in a separate target dir: `CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 CARGO_PROFILE_RELEASE_INCREMENTAL=true cargo build --release ... --target-dir <scratch>/target-fast` (~45 s vs ~6-7 min). A/B ratios hold when both sides use it; final timings, gates and shipped builds use the real LTO profile. Variant builds can run side by side in separate target dirs.
- When fixing a bug or making a behavior tweak, add or update a unit test that would have caught it. Prefer extending an existing related test over creating a new test to avoid extra setup/teardown bloat. Only create a new test when there is no related test to extend.

## Response shape

Optimize replies for scanning. The reader should get the answer from the first line and know what's next from the last.

- Keep emails brief and limited to the immediate purpose. Omit unnecessary confirmation requests, repeated reminders, and recaps of earlier emails unless requested.
- Always show me the exact email text and wait for my approval before sending, even when I initially ask you to send an email.
- Lead with the answer. When it's a command, path, or `file:line`, put that literal thing in the first line and explain after.
- Number multi-step instructions, one bounded action per step. Fold trivial steps into their neighbor.
- Rank list items by what matters most. When a list runs long, split it into "do now" vs "later" rather than leaving it flat.
- Finish one thing before raising the next. Park new issues as concise questions at the end, never mid-answer.
- Report errors matter-of-factly: location, cause, fix. Never "oh no"/"there seems to be a problem"/...
- When work is done, say what now works and give the command to see it: "Login works with magic links. Try `npm run dev`, open `/login`."
