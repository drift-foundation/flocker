#!/usr/bin/env bash
# Tests for the opt-in options --scope and --pressure-gate.
# Run with: bash flocker_cgroup_test.sh
#
# Uses a private FLOCKER_DIR and keys with a random part. Tests that need a
# systemd user manager are skipped, and counted, where there is none. The one
# memory test runs under a 100 MB limit that it sets on its own slice.
#
# Not covered here: a kill by the real systemd-oomd (it needs 20 s of real
# memory stalls, which also count towards the host's own limits). Test 6 uses a
# simulated journal for the message.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
F="${SCRIPT_DIR}/flocker"
WORK="$(mktemp -d -t flocker_cgroup.XXXXXX)"
export FLOCKER_DIR="${WORK}/pools"
K="fkt$$x${RANDOM}"             # no '-': one slice level per key
cleanup() {
	# systemd keeps an empty slice until it is stopped; stop only this run's.
	(( ${#slices[@]} == 0 )) || systemctl --user stop -- "${slices[@]}" 2>/dev/null
	rm -rf "${WORK}"
}
slices=()
trap cleanup EXIT

fail() { printf '  FAIL  %s\n' "$*" >&2; exit 1; }
eq()   { [[ "$2" == "$3" ]] || fail "$1: expected '$3', got '$2'"; }
has()  { [[ "$2" == *"$3"* ]] || fail "$1: '$3' not in '$2'"; }
psi()  { printf 'some avg10=%s avg60=0.00 avg300=0.00 total=1\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=1\n' "$2" > "$1.new"; mv "$1.new" "$1"; }
wait_for() { local i; for i in $(seq 1 100); do [[ -e "$1" ]] && return 0; sleep 0.05; done; fail "timed out waiting for $1"; }

t1_validation() {
	local a out rc
	for a in --scope=maybe --scope= --pressure-gate=0 --pressure-gate=101 --pressure-gate=5.5 --pressure-gate=; do
		rc=0; out=$("${F}" -k "${K}v" -j 1 "${a}" -- echo RAN 2>&1) || rc=$?
		eq "${a} exit" "${rc}" 2
		[[ "${out}" != *RAN* ]] || fail "${a}: command ran"
	done
}

t2_settings() {
	local out p="${WORK}/calm"; psi "${p}" 0.00; export FLOCKER_PSI_FILE="${p}"
	out=$("${F}" -k "${K}s" -j 1 -- true 2>&1); eq "plain caller is silent" "${out}" ""
	[[ ! -e "${FLOCKER_DIR}/${K}s/.pressure-gate" ]] || fail "plain caller recorded a setting"
	out=$("${F}" -k "${K}s" -j 1 --pressure-gate=20 -- true 2>&1); eq "first setter is silent" "${out}" ""
	out=$("${F}" -k "${K}s" -j 1 --pressure-gate=20 -- true 2>&1); eq "same value is silent" "${out}" ""
	out=$("${F}" -k "${K}s" -j 1 --pressure-gate=30 -- echo RAN 2>&1)
	has "mismatch warns" "${out}" "has --pressure-gate=20 (requested 30)"; has "mismatch runs" "${out}" RAN
	# The fixed value, not the requested one, is in force.
	psi "${p}" 25.00
	out=$(timeout 1 "${F}" -k "${K}s" -j 1 --pressure-gate=30 -- echo RAN 2>&1)
	[[ "${out}" != *RAN* ]] || fail "requested value used instead of the fixed one"
	# A caller that names no option is not gated by the recorded one.
	out=$("${F}" -k "${K}s" -j 1 -- echo RAN 2>&1); eq "plain caller unaffected" "${out}" RAN
	echo junk > "${FLOCKER_DIR}/${K}s/.pressure-gate"
	out=$("${F}" -k "${K}s" -j 1 --pressure-gate -- echo RAN 2>&1); eq "invalid setting exit" "$?" 2
	has "invalid setting names the file" "${out}" ".pressure-gate"
}

t3_gate() {
	local p="${WORK}/psi" d="${WORK}/g" pid out; mkdir "${d}"; export FLOCKER_PSI_FILE="${p}"
	# A running job is untouched, new ones wait, and they start when it falls.
	psi "${p}" 9.99
	"${F}" -k "${K}g" -j 2 --pressure-gate -- bash -c ": > ${d}/run1; sleep 2; : > ${d}/end1" 2>"${d}/err1" &
	wait_for "${d}/run1"
	psi "${p}" 10.00
	"${F}" -k "${K}g" -j 2 --pressure-gate -- touch "${d}/run2" 2>"${d}/err2" & pid=$!
	wait_for "${d}/end1"
	[[ ! -e "${d}/run2" ]] || fail "job started under pressure"
	# It waits without a slot: a caller without the option can take both.
	timeout 5 "${F}" -k "${K}g" -j 2 -- timeout 5 "${F}" -k "${K}g" -j 2 -- true || fail "waiter holds a slot"
	psi "${p}" 0.00
	wait "${pid}" || fail "gated job failed"
	[[ -e "${d}/run2" ]] || fail "job did not start after pressure fell"
	eq "no message below the limit" "$(< "${d}/err1")" ""
	eq "one message while waiting" "$(grep -c 'waiting to start: memory pressure 10.00% (limit 10%)' "${d}/err2")" 1
	eq "nothing else on stderr" "$(wc -l < "${d}/err2")" 1
	out=$(FLOCKER_PSI_FILE="${WORK}/none" "${F}" -k "${K}g" -j 2 --pressure-gate -- echo RAN 2>&1)
	has "no PSI runs" "${out}" RAN; eq "no PSI warns once" "$(grep -c 'no memory pressure information' <<< "${out}")" 1
}

t4_no_systemd() {
	local out rc=0
	export -n XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS
	out=$("${F}" -k "${K}n" -j 1 --scope -- echo RAN 2>&1) || rc=$?
	eq "require exit" "${rc}" 2; has "require says why" "${out}" "cannot run a job in a systemd scope"
	eq "require is one line" "$(wc -l <<< "${out}")" 1
	[[ "${out}" != *RAN* ]] || fail "command ran"
	rc=0; out=$("${F}" -k "${K}o" -j 1 --scope=try -- bash -c 'echo RAN; exit 4' 2>&1) || rc=$?
	eq "try exit" "${rc}" 4; has "try runs" "${out}" RAN; has "try warns" "${out}" "running without a systemd scope"
}

t5_scope() {
	local out rc=0 d="${WORK}/s" u pid; mkdir "${d}"
	# Transparent: stdin, arguments, exit codes, stderr.
	out=$(echo in | "${F}" -k "${K}-a.b" -j 1 --scope -- bash -c 'read x; echo "$x|$1"; echo e >&2; cat /proc/self/cgroup; exit 7' _ '$HOME %n' 2>"${d}/err") || rc=$?
	eq "exit code" "${rc}" 7; has "stdin and arguments" "${out}" 'in|$HOME %n'; eq "stderr" "$(< "${d}/err")" e
	has "slice per key" "${out}" "/flocker-${K}\\x2da.b.slice/flocker-"
	rc=0; "${F}" -k "${K}p" -j 1 --scope -- /nonexistent/cmd 2>/dev/null || rc=$?; eq "missing command" "${rc}" 127
	# No limit, and the slot is held while it runs.
	"${F}" -k "${K}p" -j 1 --scope -- bash -c 'cat /proc/self/cgroup > "$1/cg.new"; mv "$1/cg.new" "$1/cg"; exec sleep 30' _ "${d}" 2>"${d}/kill" & pid=$!
	wait_for "${d}/cg"; u=$(sed 's/^0:://' "${d}/cg")
	eq "memory.max" "$(< "/sys/fs/cgroup${u}/memory.max")" max; eq "memory.high" "$(< "/sys/fs/cgroup${u}/memory.high")" max
	rc=0; timeout 0.5 "${F}" -k "${K}p" -j 1 -- true || rc=$?; eq "slot is held" "${rc}" 124
	# SIGKILL of the whole scope frees it; it is not reported as an OOM kill.
	systemctl --user kill -s KILL "${u##*/}"
	rc=0; wait "${pid}" || rc=$?; eq "scope SIGKILL exit" "${rc}" 137; eq "plain kill is silent" "$(< "${d}/kill")" ""
	timeout 2 "${F}" -k "${K}p" -j 1 -- true || fail "slot not freed after SIGKILL of the scope"
	# Signals sent to flocker reach COMMAND, once, and its exit code comes back.
	local s
	for s in TERM INT HUP; do
		# (bash starts background jobs with SIGINT ignored: undo that first)
		( trap - INT; exec "${F}" -k "${K}p" -j 1 --scope -- bash -c 'trap "echo got >> $1; exit 9" "$2"; : > "$1.up"; while :; do sleep 0.05; done' _ "${d}/${s}" "${s}" ) & pid=$!
		wait_for "${d}/${s}.up"; kill -s "${s}" "${pid}"; rc=0; wait "${pid}" || rc=$?
		eq "${s} exit" "${rc}" 9; eq "${s} once" "$(< "${d}/${s}")" got
	done
	# If flocker alone is SIGKILLed, the job keeps its slot.
	"${F}" -k "${K}q" -j 1 --scope -- bash -c ': > "$1"; sleep 1.5' _ "${d}/orphan" & pid=$!
	wait_for "${d}/orphan"; { kill -KILL "${pid}"; wait "${pid}"; } 2>/dev/null
	rc=0; timeout 0.5 "${F}" -k "${K}q" -j 1 -- true || rc=$?; eq "orphan keeps its slot" "${rc}" 124
	timeout 5 "${F}" -k "${K}q" -j 1 -- true || fail "orphan's slot never freed"
	# With --heartbeat: ticks, exit code, stdin.
	rc=0; out=$(echo in | "${F}" -k "${K}q" -j 1 --scope --heartbeat 1 -- bash -c 'read x; echo "$x"; sleep 1.5; exit 3') || rc=$?
	eq "heartbeat exit" "${rc}" 3; has "heartbeat stdin" "${out}" in; has "heartbeat tick" "${out}" "[flocker] key=${K}q"
}

t6_oom() {
	local out rc=0 slice="flocker-${K}m.slice" hog='b=bytearray(300<<20)' bin="${WORK}/bin"
	# Real kernel OOM kills, under a limit on this key's own slice.
	systemctl --user set-property --runtime "${slice}" MemoryMax=100M MemorySwapMax=0 || fail "cannot limit the test slice"
	out=$("${F}" -k "${K}m" -j 1 --scope -- python3 -I -c "${hog}" 2>&1) || rc=$?
	local rc2=0 out2
	out2=$("${F}" -k "${K}m" -j 1 --scope -- bash -c 'python3 -I -c "$1" 2>/dev/null; sleep 0.3; echo on; exit 5' _ "${hog}" 2>&1) || rc2=$?
	systemctl --user stop "${slice}"; systemctl --user revert "${slice}" >/dev/null 2>&1
	eq "kernel OOM exit" "${rc}" 137
	eq "kernel OOM line" "$(grep '^flocker:' <<< "${out}")" "flocker: key '${K}m': job killed by the kernel OOM killer: out of memory"
	eq "child OOM exit" "${rc2}" 5; has "job goes on after a child OOM" "${out2}" on
	has "child OOM line" "${out2}" "a process of the job was killed by the kernel OOM killer"
	# SIMULATED systemd-oomd kill: a stand-in journalctl prints the messages
	# that systemd 257 wrote for a real one.
	mkdir "${bin}"; cat > "${bin}/journalctl" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do case "$a" in --unit=flocker-*) u="${a#--unit=}"; echo "$u" > "$0.unit"; echo "$u: systemd-oomd killed 1 process(es) in this unit." ;; esac; done
case " $* " in *" --unit=systemd-oomd.service "*) echo "Killed /user.slice/x/$(cat "$0.unit") due to memory pressure for /user.slice being 78.32% > 50.00% for > 20s with reclaim activity" ;; esac
STUB
	chmod +x "${bin}/journalctl"
	rc=0; out=$(PATH="${bin}:${PATH}" "${F}" -k "${K}m" -j 1 --scope -- bash -c 'kill -KILL $$' 2>&1) || rc=$?
	eq "oomd exit" "${rc}" 137
	eq "oomd line" "${out}" "flocker: key '${K}m': job killed by systemd-oomd: memory pressure for /user.slice being 78.32% > 50.00% for > 20s with reclaim activity"
}

tests=(t1_validation t2_settings t3_gate t4_no_systemd)
skipped=0
if systemd-run --user --scope --quiet --expand-environment=no -p OOMPolicy=continue true 2>/dev/null </dev/null; then
	tests+=(t5_scope t6_oom)
	slices=("flocker-${K}\\x2da.b.slice" "flocker-${K}p.slice" "flocker-${K}q.slice" "flocker-${K}m.slice")
else
	skipped=2; echo "  skip  t5_scope, t6_oom: no usable systemd user manager"
fi
# Independent (own keys and files), so they run side by side.
pids=(); for t in "${tests[@]}"; do ( trap - EXIT; "$t" ) & pids+=($!); done
failed=0
for i in "${!tests[@]}"; do
	if wait "${pids[i]}"; then echo "  ok  ${tests[i]}"; else echo "  FAIL  ${tests[i]}" >&2; failed=$(( failed + 1 )); fi
done
echo "${#tests[@]} run, ${failed} failed, ${skipped} skipped"
(( failed == 0 ))
