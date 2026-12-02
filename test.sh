#!/bin/bash
# test.sh — exercise ./heavy with real jobs. Every job is tiny (sleep, echo, one small Python allocation).
# It uses a throwaway state directory, so it never touches the slots of a gate you already run.
# Needs: bash 5.1+, flock, python3, and a systemd user manager with the memory controller (see README).
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
H="$here/heavy"

made=""
if [[ -n ${HEAVY_TEST_DIR:-} ]]; then
  mkdir -p "$HEAVY_TEST_DIR"
  export HEAVY_DIR=$HEAVY_TEST_DIR
else
  made=$(mktemp -d)
  export HEAVY_DIR=$made
fi
export HEAVY_LOG="$HEAVY_DIR/log.jsonl"
export HEAVY_LOAD_MAX=100000     # the slot tests must not depend on how busy this machine is right now
unset HEAVY_ACTIVE HEAVY_SLOTS HEAVY_MEM HEAVY_WAIT HEAVY_MAX_SECS HEAVY_PASS_ENV
: > "$HEAVY_LOG"

pass=0
fail=0
check() {   # description expected actual
  if [[ $2 == "$3" ]]; then
    echo "ok    $1"
    pass=$((pass + 1))
  else
    echo "FAIL  $1 (expected '$2', got '$3')"
    fail=$((fail + 1))
  fi
}
field() {   # name field → that field of the last log line with this name ("" when there is none)
  python3 - "$HEAVY_LOG" "$1" "$2" <<'PY'
import json, sys
value = ""
for line in open(sys.argv[1], encoding="utf-8"):
    rec = json.loads(line)
    if rec.get("name") == sys.argv[2]:
        value = rec.get(sys.argv[3])
print("" if value is None else value)
PY
}
order() {   # names in the order their log lines were written
  python3 -c 'import json, sys; print(" ".join(json.loads(l)["name"] for l in open(sys.argv[1], encoding="utf-8")))' "$HEAVY_LOG"
}
count() { grep -c "\"name\": \"$1\"" "$HEAVY_LOG"; }

echo "state directory: throwaway (HEAVY_DIR is set by this script)"

echo "-- usage"
"$H" >/dev/null 2>&1;                        check "no arguments → 64" 64 $?
"$H" sleep 1 >/dev/null 2>&1;                check "command without -- → 64" 64 $?
"$H" -d -- true >/dev/null 2>&1;             check "-d without -n → 64" 64 $?
"$H" -- vitest --watch >/dev/null 2>&1;      check "watch mode is refused → 64" 64 $?

echo "-- one job"
out=$("$H" -n hello -- echo hello);          check "stdout passes through" hello "$out"
"$H" -n rc7 -- bash -c 'exit 7';             check "exit code passes through" 7 $?
check "the run is logged with its code" 7 "$(field rc7 rc)"
out=$("$H" -n outer -- "$H" -n inner -- echo nested)
check "heavy inside heavy runs the inner command" nested "$out"
check "…without taking a second slot (no log line for it)" 0 "$(count inner)"

echo "-- two slots, three jobs"
"$H" -s 2 -n a -- sleep 5 &
"$H" -s 2 -n b -- sleep 5 &
sleep 1.5
"$H" -s 2 -n c -- true 2>"$HEAVY_DIR/c.err" &
sleep 1.5
echo "   heavy status, while a and b run and c waits:"
"$H" status | grep -v '^heavy: load=' | sed 's/^/   | /'
wait
check "a and b took both slots" "0 1" "$(printf '%s\n' "$(field a slot)" "$(field b slot)" | sort | tr '\n' ' ' | sed 's/ $//')"
check "c was told why it waits" 1 "$(grep -c "all 2 slots busy, 'c' waiting" "$HEAVY_DIR/c.err")"
check "c waited for a slot" yes "$( (( $(field c wait_s) >= 2 )) && echo yes || echo no)"
check "c then ran" 0 "$(field c rc)"

echo "-- FIFO"
"$H" -s 1 -n hold -- sleep 4 &
sleep 1
"$H" -s 1 -n first -- true 2>/dev/null &
sleep 1
"$H" -s 1 -n second -- true 2>/dev/null &
wait
check "the earlier waiter ran first" "first second" "$(order | tr ' ' '\n' | grep -E '^(first|second)$' | tr '\n' ' ' | sed 's/ $//')"

echo "-- limits"
"$H" -n hog -m 64M -- python3 -c 'b = b"x" * (300 * 2**20)' 2>/dev/null
check "a job over its memory cap is killed → 137" 137 $?
check "…and the log counts the OOM kill" 1 "$(field hog oom_kills)"
echo "   peak memory recorded for the 64M job: $(field hog mem)"
"$H" -n slow -t 2 -- sleep 60 2>/dev/null;   check "a job over its time limit is stopped → 124" 124 $?
"$H" -s 2 -n busy -- sleep 14 &              # holds slot 0 for both checks below
sleep 1
"$H" -s 1 -w 1 -n late -- true 2>/dev/null;  check "no slot within -w → 75, command never runs" 75 $?
"$H" -s 2 -l -1 -w 3 -n loaded -- true 2>"$HEAVY_DIR/loaded.err"
check "under load only slot 0 opens → 75 with a free slot 1" 75 $?
check "…and it says so" 1 "$(grep -c 'only slot 0 is open' "$HEAVY_DIR/loaded.err")"
wait

echo "-- signals and leftovers"
"$H" -n sig -- sleep 60 2>/dev/null &
pid=$!
sleep 2
kill -TERM "$pid"
wait "$pid";                                 check "SIGTERM to heavy stops the job → 143" 143 $?
check "…and the slot is free again" 1 "$("$H" status | grep -c '^slot 0: free')"
# shellcheck disable=SC2016  # the job's own bash expands $! and $HEAVY_DIR
"$H" -n left -- bash -c 'sleep 300 & echo $! > "$HEAVY_DIR/left.pid"'
kill -0 "$(cat "$HEAVY_DIR/left.pid")" 2>/dev/null
check "a background process left by the job is stopped with it" 1 $?

echo "-- detached"
name="selftest$$"
"$H" -d -n "$name" -- bash -c 'echo detached' >/dev/null; check "-d returns at once → 0" 0 $?
for _ in $(seq 1 30); do [[ -n $(field "$name" rc) ]] && break; sleep 1; done
check "the detached job ran and was logged" 0 "$(field "$name" rc)"

echo "-- heavy status, at the end:"
"$H" status | grep -v '^heavy: load=' | sed 's/^/   | /'

[[ -n $made && -d $made ]] && rm -rf -- "$made"
echo "passed $pass, failed $fail"
(( fail == 0 ))
