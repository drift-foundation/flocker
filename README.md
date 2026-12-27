# flocker — host-local slot wrapper for arbitrary commands

`flocker` is a small bash utility that caps how many processes sharing a
named key can run concurrently on a single host. It is generic: no
coupling to any specific consumer. Install one copy per host (for example
`/usr/local/bin/flocker`) so that every caller agrees on the pool layout.

How to use it well (choosing keys and N, deadlocks, resetting a pool, memory):
[EFFECTIVE-FLOCKER.md](EFFECTIVE-FLOCKER.md).

License: GPL-3.0-or-later (see `LICENSE`).

## When to reach for it

You have N independent processes that all want to run, but the host
budget (RAM, file descriptors, GPU, license seats, anything finite) only
admits K of them concurrently. The processes may be started from
unrelated parents — different shells, different lanes of a CI matrix,
different orchestration scripts — so an in-shell `xargs -P` or per-shell
job queue won't do, because each shell only sees its own queue depth.

Wrap each invocation with `flocker -k SOMEKEY -j K -- CMD…`. All
wrappers naming the same key cooperate on the same K-slot pool.
Wrappers naming different keys are independent.

Concrete example: a certification gate runs three test lanes (plain
build, ASAN build, valgrind build) in parallel, each spawning compiler
invocations with `-j $(nproc)/2`. The 16-job-per-lane budget multiplies
to 48 in-flight compiles across lanes, and the compiler's per-invocation
memory pushes the host over its physical RAM. The fix is to cap *across
lanes*, not within each lane. `flocker -k toolchain-jobs -j 16 -- $CC …`
in every lane's compile launcher gives all three lanes a shared 16-slot
pool, no matter what their per-lane parallelism setting is.

## Synopsis

```text
flocker --key KEY -j N -- COMMAND [ARGS...]
flocker -k KEY -j N -- COMMAND [ARGS...]
flocker --help
flocker --version
```

`--` is required when `COMMAND` or its arguments could be mistaken for
`flocker` options.

## Options

- `-k`, `--key KEY` — pool name. Must match `[A-Za-z0-9_.-]+` so it can
  be used as a path component. Processes naming the same key share a
  pool on the same host.
- `-j N` — pool size. The first caller for a given key fixes N; later
  callers passing a different N get a warning on stderr and use the
  size the first caller established. Persistent across processes
  because the size is recorded in a sentinel file inside the pool dir.
- `--heartbeat SECS` — print a status line to stdout every SECS seconds
  while `COMMAND` runs, for a watchdog that looks for output. Off by
  default; do not use it on a job whose stdout is data.
- `--scope[=require|try]` — run `COMMAND` in its own systemd scope, and
  report an out-of-memory kill. Off by default. See
  "Memory: scopes and the pressure gate".
- `--pressure-gate[=PCT]` — start no new job while the host is short of
  memory. Off by default; PCT is 10 when not given. Same section.
- `--help`, `--version` — informational; do not acquire a slot.

## Semantics

- **Host-local.** flocker uses `flock(2)` on regular files in a per-host
  directory. There is no cross-host coordination. Two hosts running
  independent flocker invocations against the same key see two
  independent N-slot pools.
- **Key-scoped.** Each key gets its own pool directory. Keys are
  isolated from each other.
- **First `-j` wins.** Concurrent first-callers serialize through an
  init lock; whichever holds it first writes the pool size. Later
  callers requesting a different N receive a stderr warning and run
  against the existing pool size.
- **Blocking acquisition.** A caller blocks until a slot is free, then
  `exec`s into `COMMAND`, replacing the wrapper process. The kernel
  releases the slot when `COMMAND` exits, regardless of cause: clean
  exit, crash, signal, OOM kill. There is no release logic that can be
  skipped by abnormal termination.
- **Exit code preserved.** Because the wrapper `exec`s, `COMMAND`'s
  exit status is the wrapper's exit status. No wrapping, no rewriting.
  (With `--heartbeat` or `--scope` flocker stays as the parent and returns
  `COMMAND`'s code; a death by signal N is returned as 128+N, as a shell
  reports it.)
- **stdin/stdout/stderr transparent.** The wrapper does not interpose
  on streams; `COMMAND` inherits them directly from the wrapper's
  caller.

## Memory: scopes and the pressure gate

Memory is hard to budget in advance, so flocker sets no memory limits. Two
independent options, both off by default, help when the host is really in
trouble. A caller that names neither behaves exactly as in 0.3.0, also on a
key where others use them.

The first caller to name one of them for a key fixes its value for that key,
as with `-j`; a later caller naming a different value gets a warning and
runs with the fixed one. To change it, remove `.scope` or `.pressure-gate`
from the key's pool directory; unlike `.size`, that is safe at any time.

### `--scope`: one job, one cgroup

```bash
flocker -k build-jobs -j 8 --scope -- make my-app
```

`COMMAND` runs in its own transient scope (`systemd-run --user --scope`)
under the slice `flocker-<key>.slice`, with no memory limit.

- `systemd-cgtop` shows memory and CPU per key and per job. (A `-` in a key
  appears as `\x2d`: systemd uses `-` to separate slice levels.)
- `systemd-oomd` can kill that one job, not the whole login session.
- If a job fails after an out-of-memory kill, one line on stderr says so.
  The exit code is unchanged, normally 137:

  ```text
  flocker: key 'build-jobs': job killed by systemd-oomd: memory pressure for /user.slice being 78.32% > 50.00% for > 20s with reclaim activity
  flocker: key 'build-jobs': job killed by the kernel OOM killer: out of memory
  flocker: key 'build-jobs': a process of the job was killed by the kernel OOM killer: out of memory
  ```

  A job that exits 0 is not checked. The oomd reason comes from the system
  journal, so a user who may not read that (on Debian and Ubuntu, one outside
  the groups `adm` and `systemd-journal`) gets the line without it.
- When the kernel kills one process of a job, the rest of the job goes on,
  as it does without `--scope`.
- stdin, stdout, stderr and arguments are passed through unchanged. SIGTERM,
  SIGINT and SIGHUP sent to flocker are passed on to `COMMAND`.
- **SIGKILL sent to flocker alone does not stop the job.** It runs on and
  keeps its slot until it ends. Kill the process group, or send SIGTERM.
- It adds a few milliseconds per job, and up to about a second after a
  failed one, to look for a kill in the journal.

It needs cgroup v2, a running systemd user manager and systemd 254 or newer.
Where a scope cannot be made (a container, CI, a cron job without a user
session), `--scope` refuses with one line and exit code 2, before it takes a
slot. `--scope=try` warns and runs the job without a scope.

**What the host must provide.** flocker never configures systemd-oomd. For
it to act, the service must run and a slice above the jobs must allow kills:
`ManagedOOMMemoryPressure=kill` on `user.slice` or `user@.service`, or
`ManagedOOMSwap=kill` on `-.slice`. Limits are in `oomd.conf` and
`ManagedOOMMemoryPressureLimit=`. `oomctl` prints what is in force. oomd
picks its victim among all cgroups under that slice, so protect what must
survive with `ManagedOOMPreference=avoid` on its unit.

### `--pressure-gate`: wait while memory is short

```bash
flocker -k build-jobs -j 8 --pressure-gate -- make my-app
```

Before it takes a slot, flocker reads `/proc/pressure/memory`. While
`some avg10` is at or above PCT, it waits, checks again every 1 to 2
seconds, and says so once on stderr. Running jobs are never touched, and a
waiting job holds no slot.

`some avg10` is the share of the last 10 seconds in which at least one task
was stalled on memory; reading swapped-out memory back counts. A healthy
host shows 0. The default of 10 is far below the point where systemd-oomd
acts (typically 50 to 60 percent for 20 seconds or more), so flocker stops
adding work well before anything is killed.

It does not need systemd. Without pressure information (an old kernel, or
one booted with `psi=0`), it warns once and starts the job. There is no
time limit on the wait; use `timeout(1)`. The average takes a few seconds to
react, so jobs started together in a calm moment all start.

## Pool state on disk

By default, pool state lives under `/tmp/keepers/flocker`, whatever `$TMPDIR` is:
callers that share a key must find the same pool, and processes on one host
often run with different `TMPDIR`s (one per project scratch area), which
would otherwise give each of them a private pool and no shared cap.
Override with `FLOCKER_DIR`; every caller that must share a pool needs the
same value. The pool files are created with the caller's umask, so callers
of one pool should run as one user.

```text
$FLOCKER_DIR/
├── <key>.init.lock     # provisioning serialization (per key)
└── <key>/              # pool directory
    ├── .size           # persisted N (the first writer's pool size)
    ├── .scope          # only if a caller named --scope: its value
    ├── .pressure-gate  # only if a caller named --pressure-gate: its value
    ├── 1               # token files (one per slot)
    ├── 2
    └── ...
```

- The init lock file lives **outside** the pool directory so token
  cleanup during recovery cannot touch it.
- Token files are empty regular files. The slot is held by a `flock`
  on the file's open file description, not by file contents.
- `.size` is the "provisioning completed" sentinel. Its absence means
  no successful provision has happened yet (fresh or crashed
  initializer).

Pool state is **not** auto-cleaned. On Linux with a tmpfs `/tmp`, reboot
clears it. If you use a persistent `FLOCKER_DIR`, clean it yourself when
you no longer care about the state — `rm -rf $FLOCKER_DIR/<key>` while
no callers are active is safe.

**Do not manually delete `.size` or token files while jobs are running.**
flocker can recover from a crashed initializer, but it cannot defend
against operator deletion of live state. If you blast `.size` while
jobs hold tokens, the next caller will re-provision and you will end up
with a duplicated pool — old jobs holding orphaned-inode locks, new
jobs running against fresh tokens with no interlock between them.

## Recovery from a dead initializer

If the process that holds the init lock dies before writing `.size`
(crash, SIGKILL, host reboot during init), the kernel releases the
init lock automatically. The next caller acquires the lock blockingly,
sees `.size` is absent, clears any half-created token files, and
re-provisions. No timeouts, no PID heuristics, no stale-lock detection.

This recovery path is exercised by the test suite (`flocker_test.sh`
case 8).

## Corrupt completed pool (fail closed)

A **completed** pool (`.size` present) is validated under the init lock
on every invocation: `.size` must be a positive integer, and every
token `1..N` must exist as a regular file. If validation fails — for
example, a token file was deleted while the pool was live — flocker
**fails closed**: it exits `2` with a diagnostic naming the key, the
pool directory, and the offending token, and it does **not** run
`COMMAND`.

flocker deliberately refuses to repair such a pool. Recreating a
missing token would be unsafe: a running caller may still hold the
unlinked token's inode via its inherited file descriptor, so a fresh
file at the same path would be a *second*, independently lockable
slot — the pool would silently oversubscribe.

Safe recovery, once **no callers for that key are active**:

```bash
rm -rf "$FLOCKER_DIR/<key>"     # next caller re-provisions from scratch
# — or —
export FLOCKER_DIR=/some/fresh/path
```

This behavior is exercised by `bin/flocker_test.sh` case 14. It is
distinct from dead-initializer recovery above: an *incomplete* pool
(no `.size`) is safely re-provisioned because no token can be legally
held before provisioning completes; a *completed* pool's tokens may be
held at any moment, so nothing may be mutated.

## Multi-process correctness example

```bash
# Five callers, two slots.
for i in 1 2 3 4 5; do
    flocker -k example -j 2 -- bash -c "echo started \$\$ ; sleep 2 ; echo done \$\$" &
done
wait
```

Expected output (PIDs vary): exactly two `started` lines appear
immediately, then `done` lines and new `started` lines interleave as
slots free up, ending with five `done` lines total. Peak concurrency
is two.

## Caveats and non-features

- **The wrapped command must not close inherited file descriptors
  numbered ≥ 3.** The slot is held by an fd inherited across `exec`;
  closing it would release the lock while `COMMAND` continues to run,
  letting a second caller in. Standard tools (compilers, valgrind,
  test runners) do not do this. Custom programs that explicitly close
  high-numbered fds — `closefrom(3)`, `for fd in range(3, MAX): os.close(fd)`,
  etc. — break this contract.
- **No fairness guarantees.** Acquisition order is random (each waiter
  picks a random start offset across the token files), so low-numbered
  tokens are not preferred. There is no FIFO queue.
- **No barrier mode.** A `--wait`-style "wait for all jobs to drain"
  mode is intentionally absent in this version. The naive
  implementation (sequentially acquiring blocking flocks on each
  token) does not give a true barrier under active enqueue, only a
  "wait for everyone who was running when I started" semantics, which
  is easy to misuse. If you need barrier behavior, stop producing new
  jobs first, then `wait` on your job PIDs in the producing shell.
- **No cross-host coordination.** Use a real distributed lock manager
  if that is what you need.
- **No timeouts.** Wrap `flocker` with `timeout(1)` if you need a
  bound on total acquire-plus-run time.
- **Polling interval.** When all tokens are held, the acquire loop
  polls every 50ms. This is fine for the target workload (compiles
  that take seconds to minutes). Sub-second jobs in a heavily
  contended pool will see modest scheduling jitter.

## Dependencies

- bash 4.1 or newer (for `{fd}`-style automatic descriptor assignment).
- `flock(1)` from util-linux.
- GNU coreutils `sleep` (for fractional-second arguments).

All three are present on stock Linux distributions; nothing has to be
installed on top. Only `--scope` needs systemd (254 or newer), and only
`--pressure-gate` reads `/proc/pressure/memory`.

## Exit codes

- The exit code of `COMMAND` is propagated unchanged on successful
  acquisition.
- `2` — usage error (missing or invalid `--key` / `-j`, bad option,
  no `COMMAND`), or a corrupt completed pool (invalid `.size`, or a
  token missing / not a regular file — see "Corrupt completed pool"), or
  `--scope` where no systemd scope can be made.

## License

flocker is distributed under GPL-3.0-or-later. The wrapped command
runs in a separate process via `exec`, so its license is not affected
by flocker's.

## Tests

```text
bash flocker_test.sh        # acceptance tests (private FLOCKER_DIR)
bash default_dir_test.sh    # default pool directory is host-wide
bash flocker_cgroup_test.sh # --scope and --pressure-gate; skips what needs systemd where there is none
```
