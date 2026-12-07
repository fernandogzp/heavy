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
ge() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 >= b + 0) }'; }   # a >= b, decimals allowed
decimal() { [[ $1 =~ ^[0-9]+\.[0-9]+$ ]]; }                              # a number with a fraction, like 0.042
start_of() {   # PID → its start time, field 22 of /proc/PID/stat (what a ticket records next to the PID)
  local s; s=$(< "/proc/$1/stat"); s=${s##*) }; read -r -a f <<<"$s"; echo "${f[19]}"
}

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
check "c waited for a slot" yes "$(ge "$(field c wait_s)" 2 && echo yes || echo no)"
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
"$H" -s 2 -l -1 -w 0 -n quick -- true 2>"$HEAVY_DIR/quick.err"
check "-w 0, slot 0 busy, load over the limit → 75" 75 $?
check "…the waiter said why it was waiting before it gave up" 1 "$(grep -c "'quick' waiting" "$HEAVY_DIR/quick.err")"
check "…and the exit-75 message names the load gate" 1 "$(grep 'exit 75' "$HEAVY_DIR/quick.err" | grep -c 'load')"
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

echo "-- an interrupt while waiting is logged"
"$H" -s 1 -n holdw -- sleep 7 &
sleep 1
env --default-signal=INT "$H" -s 1 -n w-term -- true 2>/dev/null &     # a background job of a script ignores SIGINT
wt=$!
env --default-signal=INT "$H" -s 1 -n w-int -- true 2>/dev/null &
wi=$!
sleep 1.5
kill -TERM "$wt"; kill -INT "$wi"
wait "$wt";                                  check "SIGTERM while waiting → 143" 143 $?
wait "$wi";                                  check "SIGINT while waiting → 130" 130 $?
check "…SIGTERM while waiting is in the log" 143 "$(field w-term rc)"
check "…SIGINT while waiting is in the log" 130 "$(field w-int rc)"
check "…with the time it had waited" yes "$(ge "$(field w-term wait_s)" 1 && echo yes || echo no)"
wait

echo "-- inside a job"
d3="inside$$"
"$H" -n parent -- "$H" -d -n "$d3" -- bash -c 'echo detached-inside' >"$HEAVY_DIR/d3.out"
check "-d inside a job returns → 0" 0 $?
for _ in $(seq 1 30); do [[ -n $(field "$d3" rc) ]] && break; sleep 1; done
check "…the detached command went through the gate and ran" 0 "$(field "$d3" rc)"
check "…it did not run in the job's foreground" 0 "$(grep -c detached-inside "$HEAVY_DIR/d3.out")"
HEAVY_ACTIVE=heavy-ghost-1.scope "$H" -n stale-marker -- echo gated >/dev/null 2>"$HEAVY_DIR/stale.err"
check "a stale HEAVY_ACTIVE (this process is not in that job) goes through the gate" 1 "$(count stale-marker)"
check "…and warns about it" 1 "$(grep -c 'HEAVY_ACTIVE' "$HEAVY_DIR/stale.err")"
"$H" -n esc-outer -- systemd-run --user --scope -q -- "$H" -n esc-inner -- echo escaped >/dev/null 2>"$HEAVY_DIR/esc.err"
check "a process that left the job's cgroup (own scope) goes through the gate" 1 "$(count esc-inner)"
out=$(systemd-run --user --scope -q --unit="heavy-legacy$$" -- env HEAVY_ACTIVE=1 "$H" -n legacy-inner -- echo legacy-ok 2>/dev/null)
check "control: an old job's HEAVY_ACTIVE=1, inside a heavy-*.scope, still runs directly" "legacy-ok 0" "$out $(count legacy-inner)"

echo "-- a ticket whose PID was reused"
sleep 60 & live=$!
true & dead=$!; wait "$dead"
q="$HEAVY_DIR/queue"
touch "$q/000000000000.$dead"
"$H" -n behind-dead-old -w 5 -- true 2>/dev/null
check "control: an old-format ticket of a dead PID is dropped, the job runs → 0" 0 $?
touch "$q/000000000000.1.$live"
"$H" -n behind-reused -w 5 -- true 2>/dev/null
check "a ticket whose PID is alive but started at another time is dropped → 0" 0 $?
touch "$q/000000000000.$live"
"$H" -n behind-old -w 1 -- true 2>/dev/null
check "control: an old-format ticket of a live PID still holds the queue → 75" 75 $?
rm -f "$q/000000000000.$live"
touch "$q/000000000000.$(start_of "$live").$live"
"$H" -n behind-live -w 1 -- true 2>/dev/null
check "control: a ticket of a live PID with its real start time holds the queue → 75" 75 $?
rm -f "$q/000000000000.$(start_of "$live").$live"
kill "$live"; wait "$live" 2>/dev/null

echo "-- waits and durations are sub-second"
t_a=$EPOCHREALTIME; "$H" -n quick-run -- sleep 0.3; t_b=$EPOCHREALTIME
w=$(field quick-run wait_s); du=$(field quick-run duration_s)
check "wait_s has a fraction (logged: $w)" yes "$(decimal "$w" && echo yes || echo no)"
check "duration_s has a fraction (logged: $du)" yes "$(decimal "$du" && echo yes || echo no)"
check "…wait_s is no longer than the whole call" yes "$(awk -v w="$w" -v a="${t_a/,/.}" -v b="${t_b/,/.}" 'BEGIN { print (w + 0 <= b - a) ? "yes" : "no" }')"
check "…duration_s covers the 0.3 s job and no more than the call" yes "$(awk -v d="$du" -v a="${t_a/,/.}" -v b="${t_b/,/.}" 'BEGIN { print (d + 0 >= 0.3 && d + 0 <= b - a) ? "yes" : "no" }')"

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
