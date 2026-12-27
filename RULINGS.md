# Rulings

Owner decisions that span Jobs, newest last. Append only: a changed decision is
a new dated entry that names the one it supersedes.

- 2026-12-27 owner (Job 002): `--scope` and `--pressure-gate` are off by default,
  and callers that name neither option behave exactly as in 0.3.0, even when the
  key has a recorded setting. The first caller to name a setting fixes its value
  for the key; a later different value warns and runs with the fixed one.
- 2026-12-27 owner: the drift toolchain removes its bundled flocker.
  `drift_test_run.py` and `deps-check` read the path from a `FLOCKER` variable,
  such as `FLOCKER=~/opt/flocker/releases/0.4.0/flocker`. If it is missing they
  refuse with a clear message and do not search `PATH`. A version change is a
  deliberate edit, and each team can see which flocker it runs.
