# act-once-gate

Work in progress, no results yet.

A small gate, written in Zig, that sits between an agent and a tool and tries to make each intended action happen once.

## Results

No results yet.
The tables below are filled from `results/experiment.json` by `render.py`.

<!-- verdict -->
<!-- /verdict -->

<!-- worlds -->
<!-- /worlds -->

<!-- calm -->
<!-- /calm -->

<!-- hunt -->
<!-- /hunt -->

<!-- uniform -->
<!-- /uniform -->

<!-- baseline -->
<!-- /baseline -->

<!-- faults -->
<!-- /faults -->

<!-- speed -->
<!-- /speed -->

<!-- source -->
<!-- /source -->

## What the gate does

An agent calls a tool to do something, for example to charge a card.
The reply can get lost, so the agent does not know whether the charge happened.

1. The gate writes an intent record with a new idempotency key to a write-ahead log (a file it appends to before it acts).
2. It syncs the file to disk, and only then sends the request.
3. It retries with the same key, also after a restart.
4. It stops sending while the last request can still arrive before the tool forgets the key.
5. It answers **done**, **failed** (surely not executed) or **unknown** (it may have happened, a person must look).

The simulator runs the gate, the network, the disk, the clock and the tool from one seed (deterministic simulation testing: the same seed gives the same run, so a failure can be replayed).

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

This first comparison is nearly decided by construction, because simulated time costs nothing and a real process needs milliseconds only to start.
So a second, harder comparison is registered next to it.
Random faults also "do as well" if, for every one of the five bugs, at least 3 of the 5 trials find it within the full 60 seconds.
Either comparison counts as a failure of this project's claim.

The uniform simulator (one fixed fault rate, crashes at random times) is reported beside the swarm simulator.
If it needs no more seeds, this README says so plainly.

**The five planted bugs:**

1. The gate sends before the intent record is synced to disk.
2. The gate uses a new key after a retry or a restart.
3. The gate reports a timeout as failed, so the agent starts over.
4. Recovery trusts a torn or corrupt record.
5. The gate keeps retrying after the tool has forgotten the key.

**Checks:** the three invariants (no two effects for one intended action; "done" means one effect and "failed" means none; every action ends in an answer) and a fourth check, an effect that nobody asked for.

**Extra rows, not part of the number:** a sixth variant that stops at the retention time and ignores the in-flight bound, a tool that ignores keys, a network that breaks the in-flight bound, and a gate clock that steps back.

## Four words

- **fired once** (`fired_once`): the effect ledger holds exactly one effect for the intended action.
- **fired twice** (`fired_twice`): the effect ledger holds two or more effects. This is the "double action" of the registered number.
- **lost** (`lost`): the effect ledger holds zero effects at the end, and nothing will try again. It is split by what the gate told the agent: failed or unknown.
- **unknown** (`unknown`): the system's own records cannot say whether the action happened. This is about what the system knows, not about the truth, so it overlaps with the three words above.

## Run it

You need Zig 0.17.1.
The baseline runs on Linux only.

```sh
zig build test
zig build sim -Dseed=7                # replay one seed and print every event
zig build sim -Dseed=7 -Dbug=2        # the same seed with planted bug 2
zig build -Doptimize=ReleaseSafe
./zig-out/bin/act-once-gate check 2 200000        # does the simulator catch bug 2?
./zig-out/bin/act-once-gate many main 1000000     # part two
./zig-out/bin/act-once-gate hunt 2 swarm 100      # part one
./zig-out/bin/act-once-gate real 2 5 60           # baseline
```

A failing seed replays byte for byte, and CI compares the traces of two runs.

## What Zig made easier

The gate takes its clock, disk and network as a compile-time parameter.
The simulator and the real Linux process compile the same gate code, with no interface objects and no mocks library.
Each planted bug is a second compile-time parameter, so the real gate contains none of them.

```zig
pub fn Gate(comptime Env: type, comptime bug: Bug) type {
    // ...
    if (bug == .send_before_sync) {
        try self.transmit(it);
        try self.env.sync();
    } else {
        try self.env.sync();
        try self.transmit(it);
    }
}
```

A simulated crash is an ordinary error value, `error.Crash`, that travels up through `try`.
The simulator catches it, throws the gate's memory away and keeps the disk.

## Where Zig did not help

The standard library changed a lot in Zig 0.16 and 0.17, so most older examples no longer compile.
The baseline uses raw Linux system calls for `fork`, pipes and `SIGKILL`.
Zig checks nothing about whether a write is durable: a missing `sync` compiles and passes every test without a crash model.

## The paper

[Where Does Exactly-Once Live?](https://arxiv.org/abs/2609.29095) (arXiv 2609.29095) measures duplicate actions of language-model agents.
It proves that checking and then retrying cannot give exactly once when a request is still on its way (Proposition 1), and that keys can, if the tool runs each key at most once (Proposition 2).
Real tools forget keys after a while, which Proposition 2 does not cover.
This repository tests that case.

## Related work

- [TigerBeetle's VOPR](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/internals/vopr.md) is the method model: one seed drives the clock, network and disk. TigerBeetle simulates a replicated database cluster. This repository simulates one small gate.
- [hormiga](https://github.com/c4milo/hormiga) is a durable execution library for Zig that saves the result of each step and retries with the same key. This gate is about the case where no retry is safe any more, and then it says unknown.
- [marionette](https://github.com/sb2bg/marionette) is a deterministic simulation testing library for Zig built on `std.Io`. This repository passes its own few calls into the gate and needs no general simulator.
- [approve-exactly-once](https://github.com/danielpuri1901/approve-exactly-once) asks who may act on one approval; this one asks what to do when nobody knows whether the action happened.

## Limits

Zero double actions depends on these assumptions.

- The tool honours an idempotency key (a name for one action that makes repeats harmless) for a documented retention time, and it remembers a refusal under the key too.
- Every copy of a request reaches the tool less than the in-flight bound after the gate read its clock to send it.
  A long pause between that read and the send counts as flight time.
- The gate's clock never runs backwards, also across a restart, because the write-ahead log (the file the gate writes before it acts) stores the time of each intent.
  The baseline uses `CLOCK_MONOTONIC`, which starts again after a reboot.
  That is fine for SIGKILL and wrong for a real deployment.
- Synced data is never damaged.
  Recovery stops at the first bad record, so damage in the middle of the log would drop later intents.
- A failed fsync and a log file whose directory entry was not synced are not modelled.
- The log is never compacted, and one gate process owns it.
- The unknown rate depends on the outages and downtimes that the generator draws.
  It is not a property of the gate alone.
