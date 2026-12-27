# Using flocker effectively

For teams that call flocker from their builds, tests and gates. It covers how
to use it well; `README.md` is the reference for what each option does. This
guide matches flocker 0.4.0.

## In short

- Wrap each heavy job, not the whole gate.
- One shared key for compiles and tests; a separate `-j 1` key for each thing
  that only one job may use at a time.
- Choose N by CPU, not by memory. The first caller fixes it.
- Leave `FLOCKER_DIR` unset, and never derive it from `TMPDIR`.
- Never ask for a key inside a job that already holds it.
- Never delete pool files while anyone uses the pool.

## Two recipes

**A shared compile and test pool.** Every team on the host uses the same key,
so at most 4 of these jobs run at once, whoever started them:

```bash
flocker --key drift-jobs -j 4 -- cc -c foo.c -o foo.o
flocker --key drift-jobs -j 4 -- ./run-one-test parser
```

**One at a time.** A test database that only one job may use:

```bash
flocker --key serial-mydb -j 1 -- ./db-tests.sh
```

Both print nothing of their own and return the command's exit code.

## Choosing a key

A key names the thing being shared, not the team or script that uses it.

| What is shared | Key | N |
| --- | --- | --- |
| The host's CPUs, for compiles and tests | one key for all teams, such as `drift-jobs` | the agreed cap |
| One database, port or device | one key each, such as `serial-mydb` or `serial-port-8080` | 1 |
| Performance measurement | one key for all who measure, such as `perf` | 1 |

- Two keys know nothing of each other. A private key for your own compiles
  takes you out of the shared cap, and the host is overloaded again.
- A `-j 1` perf key stops two measurements from overlapping. It does not make
  the host quiet: jobs under other keys still run.
- A key may hold letters, digits, `_`, `.` and `-`.

## Choosing N

Count CPUs: how many of these jobs the host should run at once, less what must
stay free for other work. A job that itself runs 4 threads counts as 4.

Do not lower N out of fear for memory. Memory use is hard to predict: many
small jobs are fine, and so is one very large one. A low N costs time every
day and still does not stop the one job that grows too large. Use the memory
options below instead.

The first caller for a key fixes N. A later caller with another `-j` gets a
warning and runs with the first value, so every script should pass the same
number. To change it, reset the pool (below).

## One flocker, one pool directory

- **Install one copy per host**, and have every script call that one. Then
  everyone agrees on options and pool layout.
- **Leave `FLOCKER_DIR` unset.** The default, `/tmp/keepers/flocker`, is the
  same for every caller. Set it only when every caller that must share the cap
  sets the same value.
- **Never derive it from `TMPDIR`.** Each project then gets a pool of its own.
- **In tests of your own scripts**, do the opposite: a private `FLOCKER_DIR`
  keeps them out of the live pools.
- **A container has its own `/tmp`**, so its pool is private to it. To share
  the host's pool, mount it, and run as the same user as the other callers:

  ```bash
  docker run --user "$(id -u):$(id -g)" \
      -v /tmp/keepers/flocker:/tmp/keepers/flocker ...
  ```

  Or run flocker on the host, around `docker run`. The slot is then held for as
  long as the `docker run` client lives, so do not use `--detach`.

## Wrap each job, not the whole gate

A gate that holds one slot from start to end counts as one job, however many
it starts, and keeps the slot while it does nothing heavy. Wrap the single
compile or test instead:

```bash
# Good: each test takes a slot for as long as it runs.
for t in tests/*.sh; do
    flocker --key drift-jobs -j 4 -- bash "$t" &
done
wait
```

Wrap the whole gate only with a key of its own, when just one gate may run at
a time: `flocker --key serial-gate -j 1 -- ./gate.sh`. The jobs inside then use
`drift-jobs`, never `serial-gate`.

### Deadlocks

flocker does not notice that a caller already holds a slot. These wait forever:

```bash
# WRONG: the inner call waits for the slot its own parent holds.
flocker --key serial-mydb -j 1 -- bash -c 'flocker --key serial-mydb -j 1 -- ./step'
```

- **The same key twice in one process tree.** With `-j 1` it always hangs. With
  a larger N it hangs once N parents hold all slots and each waits for one more,
  so it passes on a quiet host and hangs on a busy one.
- **Two keys in different order.** One job holds `serial-mydb` and waits for
  `drift-jobs`, while others hold every `drift-jobs` slot and wait for
  `serial-mydb`. If a job needs two keys, take them in the same order
  everywhere: the `-j 1` key first, then the shared pool.

  ```bash
  flocker --key serial-mydb -j 1 -- flocker --key drift-jobs -j 4 -- ./db-tests.sh
  ```

## Time limits and watchdogs

flocker waits for a slot without limit. Where you put `timeout` decides what
it measures:

```bash
flocker --key drift-jobs -j 4 -- timeout 600 ./test    # the test may run 10 minutes
timeout 600 flocker --key drift-jobs -j 4 -- ./test    # waiting counts too
```

The first is nearly always what you want: with the second, a busy host fails
tests that are fine.

`--heartbeat SECS` prints a status line every SECS seconds, for a watchdog that
stops jobs with no output:

```bash
flocker --key drift-jobs -j 4 --heartbeat 30 -- ./long-silent-test
```

- **It prints to stdout.** Do not use it on a job whose stdout is data, such as
  a report you redirect or parse.
- **It starts with the job.** While the job waits for a slot there is no output,
  so the watchdog must allow for the queue.
- **The job gets an empty stdin**, unless `--scope` is also used.

## When the host runs short of memory

Two options, each used only by the callers that name it:

```bash
flocker --key drift-jobs -j 4 --scope --pressure-gate -- ./run-one-test parser
```

- **`--scope`** runs the job in its own systemd scope. systemd-oomd can then
  kill that one job instead of your whole session, and `systemd-cgtop` shows
  which key uses the memory.
- **`--pressure-gate`** starts no new job while the host is short of memory.
  Running jobs go on.

Neither limits how much memory a job may use. The first caller to name one fixes
its value for the key, so agree on the values with the other teams.

Use `--scope=try` in scripts that also run in containers or CI: it warns and runs
the job where systemd is missing. Plain `--scope` refuses there, with exit code 2.

### Reading a reported kill

```text
flocker: key 'drift-jobs': job killed by systemd-oomd: memory pressure for /user.slice being 78.32% > 50.00% for > 20s with reclaim activity
```

The host was in trouble and this job was chosen to end it. The exit code is
usually 137. It is not a test failure, and not proof that this job used the
most memory: look at what else ran then.

- Once, on a busy host: run the job again.
- The same job each time: it needs too much memory. Fix that, or give it a
  `-j 1` key.
- 137 **without** a flocker line: something else sent SIGKILL, often a watchdog.
  Without `--scope`, flocker never reports a kill.

If a script must stop a `--scope` job, send SIGTERM to flocker, or signal the
whole process group. SIGKILL to flocker alone leaves the job running, with its
slot.

### What the host must provide

- For `--scope`: systemd 254 or newer, cgroup v2, and a user session.
- For kills by systemd-oomd: the service running, and kills allowed on a slice
  above the jobs, for example `ManagedOOMMemoryPressure=kill` on `user.slice`.
  `oomctl` shows what is in force. That is the host owner's to set, along with
  `ManagedOOMPreference=avoid` on units that must survive.
- For `--pressure-gate`: only `/proc/pressure/memory`.

## Resetting a pool

You need this to change N, or when flocker reports a pool as corrupt.

**Never delete pool files while a job of that key runs or waits.** A running
job keeps its lock on the deleted file, the next caller makes a new pool, and
twice as many jobs run. A waiting caller fails.

1. Stop everything that starts jobs with that key, in every team that uses it.
2. Check that nobody runs or waits. This lists each process using the key; it
   must print nothing:

   ```bash
   key=my-key; dir=/tmp/keepers/flocker
   lslocks --noheadings --output PID,COMMAND,PATH | grep -F "$dir/$key/"
   pgrep -af -- "flocker .*$key"
   ```

3. Remove that key's directory, and nothing else:

   ```bash
   rm -r "/tmp/keepers/flocker/my-key"
   ```

The next caller creates the pool again, with its own `-j`.

## Problems teams have met

| What you see | Cause | What to do |
| --- | --- | --- |
| More jobs run than N allows | Callers use different pool directories, once because the default followed `TMPDIR` (before 0.3.0) | Unset `FLOCKER_DIR`; use one flocker, 0.3.0 or newer |
| The same, in containers | Each container has its own `/tmp` | Mount the pool directory, or wrap `docker run` |
| Everything waits and nothing runs | A gate holds a slot while it waits for another | Wrap single jobs; take two keys in one order |
| A watchdog stops a job that never started | No heartbeat while queued | Allow for the queue in the watchdog |
| `pool sized at 4 (requested 8)` | Another caller fixed N first | Pass the same `-j`, or reset the pool |
| `pool ... is corrupt`, exit code 2 | Someone deleted pool files | Reset the pool as above |
| Exit code 137 in a test that is fine | The job was killed, perhaps for memory | Use `--scope` to see the cause |
