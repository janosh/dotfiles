---
name: cluster-runs
description: "Launch, monitor, resume and stop long compute runs on HPC login nodes, Slurm clusters or other cgroup-limited hosts: queue choice, job packing, concurrency limits, detached waiters and loops, scratch purges, GPU timing, safe kills. Use before submitting or fanning out jobs, when checking on runs, when benchmarking cluster GPUs, or when moving runs between machines."
---

# Cluster Runs

## Before launching

1. Read the per-user limits, never `nproc` (it honors `OMP_NUM_THREADS` and ignores cgroups): `cat /sys/fs/cgroup/user.slice/user-$(id -u).slice/{cpu.max,memory.max}`. Login nodes often cap each user at 4-32 CPUs and 30-100 GB.
2. Measure one process's peak RSS (plus any worker subprocesses) and GPU memory, then run `min(cpu quota, 0.8 * memory.max / RSS)` processes, reserving each process or MPS client at its measured peak before starting it: a running one cannot safely be killed later (see Stopping). Extra CPU-bound processes slow every run; extra memory gets them OOM-killed.
3. Pick the queue by expected start time, not price: `sbatch --test-only` shows the estimated start (its zero personal balance is normal when the project has hours). Use dev/debug partitions for anything that fits their limit. On free or preemptible QOS, request short walltimes with `--time-min` and make every task resumable.
4. About a minute after every submit, check the pending reason (`squeue --me -o "%.10i %.18j %.8T %R"`). A group or account limit (`QOSGrp*`, `AssocGrp*`) is shared with other users and can hold a job for hours: resubmit on another partition or cluster right away.
5. To resume a run on another machine, pin what the resume check compares: the same `uv` version, the exact Python patch (`UV_PYTHON=3.14.10`), and `UV_CONSTRAINT` with the package versions from the first run's metadata. Unset `VIRTUAL_ENV` and `CONDA_PREFIX`, which site login profiles may point at broken venvs.
6. Smoke-test one process until it writes its first good result before fanning out; a broken env otherwise burns every work-unit claim within seconds.

## Packing jobs

- Pack many tasks per allocation: queue wait, not compute, usually sets iteration speed. The batch script calls a fixed runner on the shared filesystem that rescans `tasks/` after each task, so tasks added while the job waits still run (Slurm snapshots only the batch script at submit).
- Run each task in its own subprocess, ordered by filename prefix, writing a log, a done marker the runner skips, and the git SHA or build ID (code may change between tasks of one job). Timeouts and preemption then keep finished work, and a broken task fails only itself. `python -m py_compile` task files before dropping them in.
- Fill the requested walltime with the next queued experiments rather than ending early.
- Run 2-4 lanes per GPU only where measured faster for that model and GPU type: without MPS extra lanes can lose total throughput, with MPS they can gain it.

## Launching over ssh

- Background only the long command: `ssh -n host 'cd dir; setsid nohup cmd > log 2>&1 < /dev/null &'`. Backgrounding an `a && b && cmd &` chain keeps the channel open and the call hangs.
- Remote commands run in the login shell, which may be zsh: it doesn't word-split unquoted `$var`. Pass multi-word arguments literally, or run the command through `bash -c` or a script file.
- Load-balanced aliases land on a random login node. Record `hostname` per launch, inspect via an internal hop (`ssh loginNN`), and track progress through files on the shared filesystem, not `pgrep`.
- Keep calls over a shared ControlMaster short. Sites cap concurrent sessions per connection and the master expires or dies with a gateway reboot.
- On the Mac, check local certificates and control sockets with `~/.local/bin/seek ssh status --json`. Use `~/.local/bin/seek ssh --help` to list installed profiles and aliases. If the requested alias needs a certificate or SSH master, tell the user which cluster needs Touch ID and run `~/.local/bin/seek ssh <alias>` once with access to the local SSH sockets, 1Password and network. Seek handles the gateway. Allow time for approval and a fresh code, then use `ssh -o BatchMode=yes <alias> ...`. Use group profiles or `seek ssh renew <profile>` only when explicitly requested.
- If renewal fails or approval is denied, stop and report it. Never retry credentials, run `op` directly for cluster access, inspect authenticator data or ask the user to share passwords, QR codes or one-time codes. For other hosts ask the user to log in again.
- To share one pool of work units across unequal hosts, claim each unit with an atomic `mkdir claims/<idx>` on the shared filesystem, recording host, start time and exit status in it.

## Waiters and orchestration loops

- Wait for a job by polling `sacct -j ID -n -X -o State` until a terminal state (`COMPLETED`, `FAILED`, `TIMEOUT`, `CANCELLED`, `OUT_OF_MEMORY`, `PREEMPTED`, `NODE_FAIL`). An empty `squeue` or a failed ssh call is not "done": retry with backoff.
- Run waiters, planners and dispatchers detached (`setsid nohup ... >> log 2>&1 < /dev/null &`, or a LaunchAgent / systemd user unit to survive logouts and reboots); a child of an agent or terminal session dies with it. Write a pid file and append to the log so restarts keep history.
- Give every loop a timestamped heartbeat line per cycle, and have a watchdog or the next health check flag any stage silent for a few intervals: a dead planner looks exactly like a quiet queue.
- A fixed runtime cap on a loop (e.g. 72 h) silently ends production: log the reason on exit and extend or restart it before it fires.

## Storage

- Scratch filesystems purge by file age. Extracted archives (tar, zip, wheels, cargo crates) keep their old mtimes and go first, silently breaking offline builds and envs. `touch` every extracted tree, and before relying on one, compare its file count with the archive listing.
- Sync anything that must outlive the purge window (results, checkpoints, envs you can't rebuild offline) off scratch.

## Monitoring

- Run the first health check within about 15 minutes, and on every check count errors grouped by message: progress bars advance just as fast when every result fails.
- On every check, compare `oom_kill` in `memory.events` (any increase means concurrency is too high), and check each stage separately: the last cycle of every loop, running and pending jobs per cluster with pending reasons, results since the last check. A healthy total can hide a dead cluster or model.
- Read `sacct` terminal states, not just exit codes: repeated `TIMEOUT` means a longer walltime or finer checkpoints.

## GPU timing hygiene

- Record the GPU model, node, job ID, driver/toolkit version and build ID with every timing.
- Time before/after and Rust/reference pairs in the same allocation, interleaved (A, B, A, B), with the same build profile, and quote final numbers from the release build: fast-iteration profiles can distort or invert an A/B.
- Discard the first run of a job (JIT, cold caches, lazy allocation), or repeat short workloads.
- Time only on an otherwise idle device (check `nvidia-smi` / `rocm-smi`): never on a shared login GPU, under MPS with other clients, or on a loaded login node.

## Workers, failures and resume

- Restart a long-lived worker subprocess after it dies, or one kill fails every later item in it.
- Tell infrastructure failures (BrokenPipe, exit 137 or -9 = SIGKILL, -6 under memory pressure, 143 = SIGTERM, walltime kills) apart from genuine model errors. Resume logic that counts failed items as done never retries the former: back up the outputs, strip only those records, resume.
- A resume guard keyed on source hashes rejects a resume after any code change: restart that task fresh instead of editing its manifest.
- When moving a resumable run to another host, copy only that run's named files. Never rsync a cumulative staging dir onto live run dirs: later syncs overwrite files that earlier-moved runs still append to, splicing in stale frames or dropping frames.
- Before merging resumed outputs, check their internal sequence (step or frame indices contiguous, no resets or gaps), not only the final count.

## Stopping processes

- Inside `ssh host '...'`, `pkill -f pattern` also matches and kills the remote shell running it. Use `pkill -f '[r]un_x.py'` or run a script file.
- Never pick processes to keep by direct parent: launchers like `uv run` insert intermediate processes. Walk the whole process tree or session, or match the target's full command.
- Before any kill, list exactly what will die and what must survive; afterwards, check the survivors' count is unchanged.
- Under CUDA MPS, killing one client mid-kernel can crash every co-resident client. Let it finish, or accept losing them all; killing a launcher that is not itself a CUDA client is safe.
