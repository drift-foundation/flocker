# flocker: notes for agents

flocker is a host-wide named semaphore for shell commands: one bash script,
`flocker`, on flock(2). `README.md` is its reference. Several teams on this host
run their compile and test jobs through it, so its command line, exit codes and
on-disk layout (`/tmp/keepers/flocker` by default) are a contract. Call out any
change to them explicitly in the Job and in the release note.

## Working with Baton

This project coordinates work through Baton v12. Host agents and the owner
follow the working conventions in Baton's guide `docs/EFFECTIVE-BATON.md`
(shipped in each release's top-level `docs/`, beside `INSTALL.md`). Baton
workers follow only the instructions delivered with their Run.

- Team: `flocker`. Owner: Slawomir.
- Instance: `~/baton-instances/flocker/instance/instance.json`, operated with
  `~/baton-instances/flocker/instance/distro/baton-v12-stack`. Always go through
  the team name `flocker`, a link to the live instance. Team files (unpacked
  release, image record, inputs) are in `~/baton/flocker/`.
- Never touch another team's instance, and use only this team's provider
  accounts (`claude-flocker`, `codex-flocker`).

Project rules:
- Git owner: only the owner commits, branches, tags and pushes this repository.
  Agents prepare diffs and commands.
- Releases: each one is tagged `v<version>` on the exact commit. The agent
  prepares the tag command with the full commit id; the owner runs it. Then mail
  team `drift` the version and what changed for callers.
- Host install: `~/opt/flocker/releases/<version>/flocker`. Callers pin a
  version by its full path in their `FLOCKER` variable (see `RULINGS.md`);
  `current` is only a pointer to the newest. After the owner tags a release, copy
  `flocker`, `README.md`, `EFFECTIVE-FLOCKER.md` and `LICENSE` from the tag
  (`git show v<version>:<file>`) into `~/opt/flocker/releases/<version>/`, add
  `SHA256SUMS`, make it read-only, run it, then move the `current` link. Never
  remove or change an older release folder: callers are pinned to it.
- Host work is a Job too: `job create`, then `job open-host-run`, before
  starting. Keep its notes current and finish it when done.
- Rulings: a decision for one Run is a thread ruling; owner decisions that
  span Jobs are appended, dated, to `RULINGS.md` (created with the first one).
- Mail and changes: the copilot keeps the
  `status --for-us --until-change` wait running, answers mail on the Job it
  arrived on, and waits again. Re-arm it after every wake, expiry and session
  restart, then run plain `status --for-us` once: the wait does not report mail
  that arrived before it started. Finish a mail Job once nothing is owed.

## Tests

From the repository root:

```sh
mkdir -p work/scratch
TMPDIR=$PWD/work/scratch taskset -c 0-3 bash flocker_test.sh       # while iterating
TMPDIR=$PWD/work/scratch taskset -c 0-3 bash default_dir_test.sh   # also before handoff
TMPDIR=$PWD/work/scratch taskset -c 0-3 bash flocker_cgroup_test.sh   # --scope, --pressure-gate
```

- Tests take real slots. Use a private `FLOCKER_DIR`, as `flocker_test.sh` does,
  or a unique key that the test removes afterwards, as `default_dir_test.sh`
  does. Never use the live `drift-jobs` pool.
- Cap host work at 4 CPUs in total; the machine is shared.
- Test memory pressure only inside a scope with a memory limit you set. Never
  fill the host.

## Files

- Scratch (clones, logs, test output) goes in `work/`, which git ignores, and is
  deleted when done. Never in `~` or `/tmp`.
- Everything a Job, test or watcher needs lives in this repository or in Baton,
  never at another absolute host path.
