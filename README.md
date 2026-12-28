# act-once-gate

Work in progress, no results yet.

A small gate, written in Zig, that sits between an agent and a tool and tries to make each intended action happen once.

## Pre-registration

This section was committed before the first real run.
It does not change.

**The number, part one:** how many seeds the simulator needs to find each of five planted bugs.
It is measured over 100 disjoint seed ranges, as median, 95th percentile and worst, with wall-clock seconds.

**The number, part two:** double actions in 1,000,000 seeds of the real gate against a tool that honours idempotency keys.
The target is 0.
The unknown rate stands next to it.

**Baseline:** random faults with the same running time.
The same gate code runs with a real clock, a real file and real local pipes to the tool.
Network faults happen at random and the gate process is killed with SIGKILL at random moments.
Each planted bug gets 5 trials of 60 seconds.
"The same running time" means that a trial found the bug within the median number of seconds that the simulator needed for that bug.

**Failure:** a double action, a planted bug that is never found, or random faults that do as well.
"Do as well" means that for every planted bug, at least 3 of the 5 trials find it within the simulator's median seconds.

**The five planted bugs:**

1. The gate sends before the intent record is synced to disk.
2. The gate uses a new key after a retry or a restart.
3. The gate reports a timeout as failed, so the agent starts over.
4. Recovery trusts a torn or corrupt record.
5. The gate keeps retrying after the tool has forgotten the key.

**Extra rows, not part of the number:** a sixth variant that stops at the retention time and ignores the in-flight bound, a simulator with one fixed fault rate and crashes at random times, a tool that ignores keys, and a network that breaks the in-flight bound.

## Four words

- **fired once** (`fired_once`): the effect ledger holds exactly one effect for the intended action.
- **fired twice** (`fired_twice`): the effect ledger holds two or more effects. This is the "double action" of the registered number.
- **lost** (`lost`): the effect ledger holds zero effects at the end, and nothing will try again. It is split by what the gate told the agent: failed or unknown.
- **unknown** (`unknown`): the system's own records cannot say whether the action happened. This is about what the system knows, not about the truth, so it overlaps with the three words above.
