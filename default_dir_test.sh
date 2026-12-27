#!/usr/bin/env bash
# The default pool directory is host-wide and does not follow $TMPDIR:
# a -j 1 slot held by a caller with one TMPDIR blocks a caller with another.
# Run with: bash default_dir_test.sh    (uses the real default directory, removes its key afterwards)
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLOCKER="${SCRIPT_DIR}/flocker"
DEFAULT_DIR=/tmp/keepers/flocker
unset FLOCKER_DIR
WORK="$(mktemp -d -t flocker_default_dir.XXXXXX)"
key="test-default-dir-$$-${RANDOM}"
cleanup() { [[ -n "${holder:-}" ]] && kill "${holder}" 2>/dev/null; rm -rf "${WORK}" "${DEFAULT_DIR:?}/${key}" "${DEFAULT_DIR}/${key}.init.lock"; }
trap cleanup EXIT
fail() { printf '  FAIL  %s\n' "$1" >&2; exit 1; }
mkdir -p "${WORK}/a" "${WORK}/b"

TMPDIR="${WORK}/a" "${FLOCKER}" -k "${key}" -j 1 -- true || fail "first call failed"
[[ -f "${DEFAULT_DIR}/${key}/.size" ]] || fail "pool not created under ${DEFAULT_DIR}"
[[ ! -e "${WORK}/a/flocker" ]] || fail "pool created under \$TMPDIR"
printf '  ok  default directory ignores TMPDIR\n'

TMPDIR="${WORK}/a" "${FLOCKER}" -k "${key}" -j 1 -- bash -c ": > ${WORK}/started; sleep 30" &
holder=$!
for _ in $(seq 1 200); do [[ -e "${WORK}/started" ]] && break; sleep 0.05; done
[[ -e "${WORK}/started" ]] || fail "holder never acquired its slot"
TMPDIR="${WORK}/b" timeout 2 "${FLOCKER}" -k "${key}" -j 1 -- true; rc=$?
[[ "${rc}" == 124 ]] || fail "second caller with another TMPDIR was not blocked (rc=${rc}): separate pools"
printf '  ok  callers with different TMPDIRs share one pool\n'
echo "all tests passed"
