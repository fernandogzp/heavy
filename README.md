# heavy

One gate for heavy jobs on one machine. A heavy job is a test suite, a build, a browser run, a video encode,
a `git repack`: anything that can eat the CPU or the memory.

`heavy -- <command>` waits for a free slot, runs the command under a memory cap, and frees the slot when the
command and everything it started are gone.

## The problem

Several coding agents work on the same server, each in its own session. Each one follows the rule "one heavy
job at a time, under a memory cap". Each one obeys it. Together they still start many suites at once, because
no session can see the others. The machine goes into swap and the kernel kills something at random.

This script was written after exactly that happened on a small server: the out-of-memory killer destroyed a
browser test run while every session was following its own rule. The rule was fine. It was applied per
session, and the limit belongs to the machine.

## How it works

- **Slots.** There are N slots for the whole machine (default 2). A slot is a file, and holding it is an
  `flock` on that file. The kernel drops the lock when the holder dies, so a crashed job cannot keep a slot.
- **FIFO.** A waiter takes a numbered ticket. Only the oldest live ticket looks for a slot.
- **Load gate.** Slot 0 is always open. The other slots open only while the 1-minute load average is at or
  below a threshold (default 8). So one heavy job always makes progress, and a second one joins only when the
  machine can take it.
- **Memory cap.** The job runs in its own transient systemd scope with `MemoryMax` (default 4G) and
  `MemorySwapMax=0`. A job that outgrows its cap is killed inside its own cgroup. It cannot push the machine
  into swap.
- **Time limit.** A job may hold a slot for 3 hours by default (`-t`). After that it gets SIGTERM, 10 seconds,
  and then the scope is stopped.
- **Leftovers.** When the command ends, the scope is stopped. Browsers and dev servers the job left behind
  die with it.
- **Detached mode.** `heavy -d -n NAME -- <command>` runs the same thing as `heavy-NAME.service` in the user
  manager, so it survives a dropped SSH session.
- **Status and log.** `heavy status` shows the slots, who holds them, and who waits. Every run writes one
  JSON line with its wait, duration, exit code and peak memory. Read the peak to choose `-m`.
- **Nesting.** A `heavy` inside a heavy job runs its command directly. It does not take a second slot, so a
  suite that calls `heavy` itself cannot deadlock.
- **Watch modes are refused.** `--watch` never exits and would hold a slot forever.

`./heavy --help` prints every option, the exit codes and the environment variables.

## A real session

This is the output of a script that prints each command and then runs it. Nothing below was typed by hand.
The machine was busy at the time: the load average was above the threshold, so the load gate shows up in
the message that `second` prints while it waits.

```
$ export HEAVY_DIR=$(mktemp -d)   # a throwaway state directory for this demo
$ ./heavy -n sum -m 256M -- python3 -c "print(sum(range(10**7)))"
49999995000000
$ tail -n 1 "$HEAVY_DIR/log.jsonl"
{"ts": 1796228075.823, "name": "sum", "slot": 0, "wait_s": 0, "duration_s": 1, "rc": 0, "mem": "6M", "oom_kills": 0, "cap": "256M", "cmd": "python3 -c print(sum(range(10**7)))", "pid": 1797828}
$ ./heavy -s 1 -n first -- sleep 6 &
$ sleep 1; ./heavy -s 1 -n second -- echo "second ran"
heavy: load 17.83 > 8, only slot 0 is open and it is busy; 'second' waiting (queue 1, ≤ 7200s). slot 0: pid=1797901 name=first since=16:14:36Z max=10800s cmd=sleep 6 ; 
second ran
$ ./heavy -n too-big -m 64M -- python3 -c "b = b\"x\" * (300 * 2**20)"; echo "exit code: $?"
_: line 6: 1798492 Killed                  nice -n "$HEAVY_NICE" ionice -c2 -n7 env --default-signal=INT,QUIT "$@" {HEAVY_LOCK_FD}>&-
exit code: 137
$ ./heavy -n too-slow -t 2 -- sleep 60; echo "exit code: $?"
heavy: 'too-slow' held its slot for 2s (-t) — stopping it
Terminated
exit code: 124
$ ./heavy status
heavy: load=20.37 (slots 1+ open only while load ≤ 8)  dir=/tmp/tmp.h5471PgUJi
slot 0: free
waiting: 0 
recent:
  12-02 16:14 sum                      rc=0 wait=0s dur=1s peak=6M
  12-02 16:14 first                    rc=0 wait=0s dur=6s peak=1M
  12-02 16:14 second                   rc=0 wait=6s dur=2s peak=1M
  12-02 16:14 too-big                  rc=137 wait=0s dur=2s peak=64M oom=1
  12-02 16:14 too-slow                 rc=124 wait=0s dur=2s peak=1M
```

What to read in it:

- The JSON line is the log record of the first job: peak memory 6M under a 256M cap.
- `second` waited 6 seconds for the only slot, then ran.
- `too-big` tried to allocate 300 MB under a 64M cap. It was killed (exit 137) and the log shows `oom=1`.
- `too-slow` was stopped after its 2-second limit (exit 124).

## Install

It is one bash script. Copy `heavy` to a directory in your `PATH`.

Settings are flags or environment variables. Every caller on the machine should use the same slot count.

| Flag | Variable | Default | Meaning |
|---|---|---|---|
| `-s` | `HEAVY_SLOTS` | 2 | heavy jobs allowed at once |
| `-m` | `HEAVY_MEM` | 4G | memory cap of one job |
| `-l` | `HEAVY_LOAD_MAX` | 8 | slots 1 and up open only at or below this load |
| `-t` | `HEAVY_MAX_SECS` | 10800 | longest time a job may hold a slot, 0 = no limit |
| `-w` | `HEAVY_WAIT` | 7200 | longest wait for a slot |
|  | `HEAVY_DIR` | `${XDG_STATE_HOME:-~/.local/state}/heavy` | slots, queue and log |

## Requirements

- Linux with a systemd user manager and a user bus (`systemd-run --user` must work in your shell).
- cgroup v2 with the memory controller delegated to the user manager.
- bash 5.1 or newer (`wait -n -p`), `flock`, `python3` (it writes the log line), and an `env` that has
  `--default-signal`.

Tested in two places: my machine (Ubuntu 24.04, systemd 255, bash 5.2, GNU coreutils 9.4, util-linux 2.39, arm64)
and GitHub's ubuntu-24.04 runner, where `test.sh` runs on every push. Nothing else has been tried.

## Tests

The same lint and tests run on GitHub on every push: see [`.github/workflows/ci.yml`](.github/workflows/ci.yml).

`./test.sh` runs real jobs through the gate in a throwaway state directory. The jobs are tiny: `sleep`,
`echo`, and one Python allocation that is meant to be killed. This is its real output:

```
state directory: throwaway (HEAVY_DIR is set by this script)
-- usage
ok    no arguments → 64
ok    command without -- → 64
ok    -d without -n → 64
ok    watch mode is refused → 64
-- one job
ok    stdout passes through
ok    exit code passes through
ok    the run is logged with its code
ok    heavy inside heavy runs the inner command
ok    …without taking a second slot (no log line for it)
-- two slots, three jobs
heavy: all 2 slots busy, 'a' waiting (queue 1, ≤ 7200s). slot 0: pid=1803414 name=b since=16:15:53Z max=10800s cmd=sleep 5 ; 
   heavy status, while a and b run and c waits:
   | slot 0: busy  pid=1803414 name=b since=16:15:53Z max=10800s cmd=sleep 5 
   | slot 1: busy  pid=1803413 name=a since=16:15:55Z max=10800s cmd=sleep 5 
   | waiting: 1 c
   | recent:
   |   12-02 16:15 hello                    rc=0 wait=0s dur=0s peak=1M
   |   12-02 16:15 rc7                      rc=7 wait=0s dur=1s peak=2M
   |   12-02 16:15 outer                    rc=0 wait=0s dur=0s peak=1M
ok    a and b took both slots
ok    c was told why it waits
ok    c waited for a slot
ok    c then ran
-- FIFO
ok    the earlier waiter ran first
-- limits
ok    a job over its memory cap is killed → 137
ok    …and the log counts the OOM kill
   peak memory recorded for the 64M job: 64M
ok    a job over its time limit is stopped → 124
ok    no slot within -w → 75, command never runs
ok    under load only slot 0 opens → 75 with a free slot 1
ok    …and it says so
-- signals and leftovers
ok    SIGTERM to heavy stops the job → 143
ok    …and the slot is free again
ok    a background process left by the job is stopped with it
-- detached
ok    -d returns at once → 0
ok    the detached job ran and was logged
-- heavy status, at the end:
   | slot 0: free
   | slot 1: free
   | waiting: 0 
   | recent:
   |   12-02 16:16 loaded                   rc=75 wait=3s dur=0s peak=None
   |   12-02 16:16 busy                     rc=0 wait=0s dur=14s peak=2M
   |   12-02 16:16 sig                      rc=143 wait=0s dur=2s peak=None
   |   12-02 16:16 left                     rc=0 wait=0s dur=0s peak=2M
   |   12-02 16:16 selftest1803237          rc=0 wait=0s dur=0s peak=2M
passed 25, failed 0
```

The tests depend on timing. Two earlier versions of `test.sh` each failed one check on a loaded machine, and
both times the fault was in the test: it expected a slot to stay busy longer than it did. The version here
passed twice in a row with the load average between 11 and 15. On a much slower machine a check could still
fail for the same reason.

## Limits and failure modes

- **It is cooperative.** Nothing forces a command through the gate. A session that runs its suite directly
  is invisible to it. Pair it with whatever you use to make agents call it.
- **One user.** The default state directory is per user. A waiter counts as alive when `kill -0` on its
  PID succeeds, and that fails for another user's process. Sharing one state directory between users was
  not tested.
- **Slots count jobs, not cores.** One job can still use every CPU. `CPUWeight=50` only lowers its share
  when something else wants the CPU.
- **The load gate lags.** It reads the 1-minute load average, which moves slowly.
- **Waiters poll every 2 seconds.** A waiter starts up to 2 seconds after a slot is free. Waits and
  durations in the log are whole seconds.
- **A short `-w` can time out silently.** With `-w 1` a waiter sometimes exits 75 before it has printed why
  it was waiting. This showed up in the tests.
- **`HEAVY_ACTIVE` is inherited.** Anything started from inside a job carries `HEAVY_ACTIVE=1`. A terminal
  multiplexer or a daemon started there will skip the gate later. For the same reason `-d` inside a job is
  ignored and the command runs in the foreground.
- **`heavy -d` needs a free unit name.** A second `-d` with the same name fails while the first unit exists.

These three come from reading the code. They were not tested:

- If `heavy` itself is killed with SIGKILL, the job keeps running and keeps its slot until it ends, and the
  time limit is no longer enforced.
- If a waiter is killed with SIGKILL and its PID is later reused by another process of the same user, its
  ticket looks alive and the queue waits behind it until that process exits.
- On a kernel without `memory.peak`, the log's `mem` field is empty.

## Licence

MIT. See [LICENSE](LICENSE).

Fernando Gutiérrez Pardo
