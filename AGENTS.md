# Notes for coding agents

One gate for heavy jobs on one machine: slots, a queue and a memory cap.

## Layout

- `heavy`: the script
- `test.sh`: real jobs through the gate, in a throwaway state directory
- `README.md`: every command block in it is the real output of a real run.
- `.github/workflows/ci.yml`: runs the lint and the tests below on every push.

## Check your work

Run these before you say a change is done. CI runs the same commands.

```
shellcheck -S warning heavy test.sh
./test.sh
```

## Rules

- Keep it small: no new dependencies, no new files unless the change needs them.
- A change in behaviour needs a test that fails without it.
- Never write an output into the README by hand. Run the command and paste what it printed. If a number in the
  README changes, run it again.
- Say what you did not test.
- Do not change `LICENSE`.
