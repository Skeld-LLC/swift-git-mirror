#!/bin/bash
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# The checks a version needs before it is tagged (docs/RELEASING.md). Apple platforms only, like the package. Run from anywhere:
#   scripts/release-checks.sh               all of it
#   scripts/release-checks.sh mutations     only the mutation check (add ids for only those)
#   scripts/release-checks.sh quick H6 H7   the whole suite, then only the mutations named
# Prints one "RESULT|..." line per check, writes the same lines to release-checks.txt, and exits with 1 if any check failed.
# The mutation check edits Sources/ and puts it back, so it refuses to start while Sources/ has changes that are not committed.
set -u
cd "$(dirname "$0")/.." || exit 1
if ! git diff --quiet HEAD -- Sources || [ -n "$(git ls-files --others --exclude-standard Sources)" ]; then
    echo "Sources/ has changes that are not committed. Commit or stash them first: the mutation check would throw them away." >&2; exit 1
fi
# H11 cannot be caught by any test (docs/CRASH_SAFETY.md says why). Everything else must be.
EXPECTED_SURVIVORS=" H11 "
OUT=release-checks.txt
: > "$OUT"
LIMIT=900                                                      # seconds; a run that hangs is a failure of the check, not a caught mutation
TIMED_OUT=142                                                  # what the shell reports for a command that SIGALRM ended
bad=0
result() { echo "RESULT|$*" | tee -a "$OUT"; }
fail() { bad=1; result "$*"; }
run() { perl -e 'alarm shift; exec @ARGV' "$LIMIT" "$@"; }    # macOS has no `timeout`
failed_tests() { grep -E '✘ Test "' "$1" | sed -E 's/.*✘ Test "([^"]*)".*/\1/' | sort -u | paste -sd ';' -; }
counts() { grep -E 'Test run with [0-9]+ tests?.* (passed|failed)' "$1" | tail -1 | sed -E 's/.*Test run with ([0-9]+) tests?.*/\1/'; }
restore() { git checkout -q -- Sources; }
what="${1:-all}"; shift || true
case "$what" in all|quick|mutations) ;; *) echo "usage: release-checks.sh [all | mutations [ids] | quick <ids>]" >&2; exit 64;; esac
ids="$*"
[ -z "$ids" ] && ids=$(python3 scripts/mutations.py list | cut -f1)

if [ "$what" != mutations ]; then
    # 1. The whole suite, as it is. Nothing else means anything if this fails.
    run swift test > suite.log 2>&1; rc=$?
    line="suite|rc=$rc|tests=$(counts suite.log)|failed=$(failed_tests suite.log)|commit=$(git rev-parse --short HEAD)"
    if [ $rc -ne 0 ] || [ -z "$(counts suite.log)" ]; then fail "$line"; tail -40 suite.log; exit 1; fi
    result "$line"
fi

if [ "$what" = all ]; then
    # 2. The kill tests under load: every core busy and a disk writer going, five times. Where a kill lands depends on load; the invariant must not.
    cores=$(sysctl -n hw.ncpu)
    for i in 1 2 3 4 5; do
        pids=()
        for _ in $(seq 1 $((cores * 2))); do yes > /dev/null & pids+=($!); done
        ( while true; do dd if=/dev/zero of=load.bin bs=1m count=256 2>/dev/null; sync; rm -f load.bin; done ) & pids+=($!)
        run swift test --filter CrashTests > kill-$i.log 2>&1; rc=$?
        load=$(sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1}')
        kill "${pids[@]}" 2>/dev/null; wait 2>/dev/null; rm -f load.bin
        spread=$(grep -o 'arbitrary-moment kills: .*' kill-$i.log | head -1)
        line="kill-under-load|run=$i|rc=$rc|load=$load|tests=$(counts kill-$i.log)|failed=$(failed_tests kill-$i.log)|$spread"
        if [ $rc -ne 0 ] || [ -z "$(counts kill-$i.log)" ]; then fail "$line"; else result "$line"; fi
    done
fi

# 3. The mutation check: each claim removed in turn (scripts/mutations.py). Caught = some test fails. The quick suites run first; the kill tests only
#    if they catch nothing, so a row says where it was first caught.
trap restore EXIT
swift build --build-tests > /dev/null 2>&1 || { fail "mutation|the unchanged source does not build"; exit 1; }
for id in $ids; do
    restore
    if ! python3 scripts/mutations.py apply "$id"; then fail "mutation|$id|NOT-APPLIED"; continue; fi
    if ! swift build --build-tests > build-$id.log 2>&1; then fail "mutation|$id|BUILD-ERROR"; continue; fi
    log=mut-$id.log; where="quick suites"
    run swift test --skip CrashTests > "$log" 2>&1; rc=$?
    if [ $rc -eq 0 ]; then log=mutk-$id.log; where="kill tests"; run swift test --filter CrashTests > "$log" 2>&1; rc=$?; fi
    if [ $rc -eq $TIMED_OUT ]; then fail "mutation|$id|TIMED-OUT|$where"
    elif [ $rc -ne 0 ]; then result "mutation|$id|caught|$where|$(failed_tests "$log")"
    elif [[ "$EXPECTED_SURVIVORS" == *" $id "* ]]; then result "mutation|$id|survived, as docs/CRASH_SAFETY.md says"
    else fail "mutation|$id|SURVIVED"; fi
done
[ $bad -eq 0 ] && result "all checks passed" || result "SOMETHING FAILED, see above"
exit $bad
