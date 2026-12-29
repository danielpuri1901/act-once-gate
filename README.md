# act-once-gate

**Stops an AI agent from doing the same thing twice, for example charging a card twice.**

An agent sends a payment, and the reply gets lost.
Did the payment go through?
If the agent tries again, the customer may pay twice.
This project sits between the agent and the payment tool.
It writes down each action before it sends it, and it uses the same ID for every retry.
When it cannot be sure, it says "unknown".

**Result:** 4.5 million actions in a simulation with crashes and lost messages, and none happened twice.
For 6.6% of them the answer was "unknown", so a person has to look.

**Why Zig:** Zig is a small language that wants to be as fast as C, but easier and safer.
The same code runs with a fake clock and disk in the simulation, and with real ones outside it.

**Limit:** the tool must remember the ID.
With a tool that ignores it, 44% of the actions happened twice.

<details>
<summary>How to run it, all numbers, and how it was tested</summary>

A small gate, written in Zig, that sits between an agent and a tool and tries to make each intended action happen once.

## Results

<!-- headline -->
- The real gate fired no intended action twice in 1,000,000 seeds (4,498,510 actions).
  It answered unknown for 6.63% of the actions.
- The simulator found 5 of 5 planted bugs, each in all seed ranges that it tried.
- A real process with SIGKILL and network faults found 3 of 5 in 60-second trials.
  It never found bug 1 (send before sync) and bug 4 (recovery trusts a damaged record).
- Against a tool that ignores keys, the same gate fired 1,993,190 of 4,498,510 actions twice.
  No gate can guarantee exactly once with such a tool.
- Bug 4 showed up first as "an effect that nobody asked for" in 97 of 100 seed ranges.
  That is the fourth check, not one of the three invariants.
<!-- /headline -->

`render.py` fills every block in this section from `results/experiment.json`.

### Did it fail by its own rules?

The rules are under Pre-registration.

<!-- verdict -->
| failure rule | happened |
| --- | --- |
| a double action in the main world | no |
| a planted bug never found by the simulator | no |
| random faults do as well, same running time | no |
| random faults do as well, full 60 seconds | no |
<!-- /verdict -->

Two of these answers need care.
The "same running time" row was nearly decided before the run, because simulated time costs nothing.
The "full 60 seconds" row is "no" only because of bugs 1 and 4.
Both need a power loss, and SIGKILL is not a power loss.
For the other three bugs, random faults on a real process are good enough.

Zero double actions follows from the assumptions under Limits.
The run checks that the code keeps to them.
The last two rows of the next table show what happens when an assumption breaks.

### Part two: 1,000,000 seeds for each row

Only the first row carries the registered number.

<!-- worlds -->
| tool and network | seeds | actions | fired once | fired twice | lost, told failed | lost, told unknown | unknown (rate) | unknown that fired | unknown that was lost |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| keys honoured | 1,000,000 | 4,498,510 | 3,874,917 | 0 (max 1) | 429,137 | 194,456 | 298,191 (6.63%) | 103,735 | 194,456 |
| keys ignored | 1,000,000 | 4,498,510 | 1,881,727 | 1,993,190 (max 30) | 429,137 | 194,456 | 298,191 (6.63%) | 103,735 | 194,456 |
| in-flight bound broken | 1,000,000 | 4,498,510 | 3,610,586 | 264,199 (max 4) | 424,286 | 199,439 | 327,347 (7.28%) | 127,908 | 199,439 |
| gate clock steps back | 1,000,000 | 4,498,510 | 3,904,528 | 30,856 (max 4) | 448,206 | 114,920 | 168,325 (3.74%) | 53,405 | 114,920 |
<!-- /worlds -->

<!-- calm -->
108,986 of 1,000,000 seeds (10.90%) had an outage or a gate downtime longer than the retention. In all other seeds, 3.13% of actions ended unknown.
<!-- /calm -->

### Part one: seeds needed to find each planted bug

100 disjoint seed ranges for each row.
"Full" draws a different fault mix for each seed (swarm testing) and crashes at I/O steps.
"Uniform" uses one fixed fault rate and crashes at random times.
The times are tiny because simulated time costs nothing.

<!-- hunt -->
| planted bug | simulator | ranges that found it | seeds median | seeds p95 | seeds worst | time median | time p95 | time worst | most common violation |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1. send before sync | full | 100/100 | 10 | 42 | 88 | 0.076 ms | 0.259 ms | 0.539 ms | fired twice |
| 1. send before sync | uniform | 100/100 | 87 | 287 | 549 | 0.835 ms | 2.86 ms | 5.17 ms | fired twice |
| 2. new key on retry | full | 100/100 | 1 | 3 | 4 | 0.009 ms | 0.021 ms | 0.062 ms | fired twice |
| 2. new key on retry | uniform | 100/100 | 1 | 4 | 6 | 0.018 ms | 0.042 ms | 0.086 ms | fired twice |
| 3. timeout reported as failed | full | 100/100 | 1 | 3 | 6 | 0.01 ms | 0.023 ms | 0.052 ms | fired twice |
| 3. timeout reported as failed | uniform | 100/100 | 1 | 4 | 7 | 0.017 ms | 0.047 ms | 0.067 ms | fired twice |
| 4. recovery trusts a damaged record | full | 100/100 | 3,325 | 12,636 | 24,911 | 21.3 ms | 79 ms | 158 ms | unrequested effect |
| 4. recovery trusts a damaged record | uniform | 100/100 | 49,433 | 180,339 | 350,790 | 320 ms | 1.16 s | 2.28 s | unrequested effect |
| 5. retry after retention | full | 100/100 | 14 | 64 | 112 | 0.111 ms | 0.511 ms | 0.754 ms | fired twice |
| 5. retry after retention | uniform | 100/100 | 225 | 1,225 | 2,525 | 2.08 ms | 11.5 ms | 23.9 ms | fired twice |
| 6. extra: ignores the in-flight bound | full | 100/100 | 330 | 1,634 | 3,668 | 2.32 ms | 11.2 ms | 25.6 ms | fired twice |
| 6. extra: ignores the in-flight bound | uniform | 100/100 | 13,197 | 84,542 | 127,348 | 124 ms | 815 ms | 1.21 s | fired twice |
<!-- /hunt -->

<!-- uniform -->
The uniform simulator also found every planted bug. Median seeds needed, uniform against full: bug 1: 87 against 10, bug 2: 1 against 1, bug 3: 1 against 1, bug 4: 49,433 against 3,325, bug 5: 225 against 14.
<!-- /uniform -->

So for bugs 2 and 3 the uniform simulator needs no more seeds at the median.
For the other bugs the full simulator needs fewer.
Uniform faults inside the simulator still found every bug in at most a few seconds.
The simulator itself, with its virtual clock and its power losses, helps more than the fault mix does.

### Baseline: a real process

A missing sync (bug 1) cannot show up here, because SIGKILL does not lose the page cache.
A missing checksum (bug 4) did not show up either: SIGKILL does not tear a small write that already returned.
For bugs 2, 3 and 5 a real process with random faults is enough, because it finds them in seconds.

<!-- baseline -->
| planted bug | trials that found it in 60 s | median time when found | found in the same time as the simulator | episodes | SIGKILLs |
| --- | --- | --- | --- | --- | --- |
| none, the real gate | 0/1 | - | - | 84 | 837 |
| 1. send before sync | 0/5 | - | 0/5 (within 0.076 ms) | 409 | 4,068 |
| 2. new key on retry | 5/5 | 525 ms | 0/5 (within 0.009 ms) | 5 | 71 |
| 3. timeout reported as failed | 5/5 | 896 ms | 0/5 (within 0.01 ms) | 5 | 51 |
| 4. recovery trusts a damaged record | 0/5 | - | 0/5 (within 21.3 ms) | 408 | 4,005 |
| 5. retry after retention | 5/5 | 2.09 s | 0/5 (within 0.111 ms) | 22 | 218 |
| 6. extra: ignores the in-flight bound | 2/5 | 35.2 s | 0/5 (within 2.32 ms) | 344 | 3,496 |
<!-- /baseline -->

### What the worlds contained

<!-- faults -->
| in the main world | count |
| --- | --- |
| process crashes | 1,281,234 |
| power losses | 1,317,966 |
| damaged log tails | 283,519 |
| requests sent | 13,266,368 |
| requests lost | 5,218,046 |
| acks lost | 2,385,959 |
| redeliveries | 1,346,673 |
| late commits | 135,623 |
| key replays | 4,626,696 |
| expired key arrivals | 0 |
| refusals | 893,382 |
| unfinished | 0 |
| seeds with long blackout | 108,986 |
<!-- /faults -->

<!-- speed -->
The 1,000,000 main seeds took 2.4 s on 4 threads (417,664 seeds per second).
<!-- /speed -->

<!-- source -->
Source: [the run](https://github.com/danielpuri1901/act-once-gate/actions/runs/52273528226), commit `f9dd393`, Zig 0.17.1, 4 x AMD EPYC 9V45 96-Core Processor.
<!-- /source -->

## What the gate does

An agent calls a tool to do something, for example to charge a card.
The reply can get lost, so the agent does not know whether the charge happened.

1. The gate writes an intent record with a new idempotency key to a write-ahead log (a file it appends to before it acts).
2. It syncs the file to disk, and only then sends the request.
3. It retries with the same key, also after a restart.
4. It stops sending while the last request can still arrive before the tool forgets the key.
5. It answers **done**, **failed** (surely not executed) or **unknown** (it may have happened, a person must look).

The simulator runs the gate, the network, the disk, the clock and the tool from one seed.
This is deterministic simulation testing: the same seed gives the same run, so you can replay a failure.
A late commit is a request that the tool runs after the sender stopped waiting for it.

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
The simulator and the real Linux process compile the same gate code, with no interface objects and no mocking library.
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
Zig does not check that a write is durable.
A missing `sync` compiles, and here only a crash model with power loss found it.
The part two runner first copied each thread's counts before the thread had ended.
A by-value capture in a `for` loop did that, and the compiler did not warn.
CI then reported fewer seeds than it was asked for.
The runner now stops if a seed is missing.

## The paper

[Where Does Exactly-Once Live?](https://arxiv.org/abs/2609.29095) (arXiv 2609.29095) measures duplicate actions of language-model agents.
It proves that checking and then retrying cannot give exactly once when a request is still on its way (Proposition 1), and that keys can, if the tool runs each key at most once (Proposition 2).
A real tool can forget a key after a retention time, and Proposition 2 does not cover that.
This repository tests that case.

<!-- paper -->
| item | paper | this repository | gap |
| --- | --- | --- | --- |
| Duplicate rate when every write takes a key | 28% falls to 4% (language-model agents) | 0 fired twice in 4,498,510 actions | Theirs measures agents. Ours measures gate code under a fault model. |
| Same key on the retry | 0% duplicates in 432 re-issues | the gate has no other choice | Their tool never forgets a key. |
| New key on the retry | seen only twice | planted bug 2, median seeds to find it: 1 | Two cases are too few for a rate. |
| Proposition 1: a late commit beats read-back | proof | no keys: 1,993,190 fired twice | This gate never reads back, so it does not test verification. |
| Proposition 2: keys suffice | proof, for a tool that runs each key at most once | bound broken: 264,199 fired twice; clock steps back: 30,856 | A real tool can forget a key. The proof does not cover that. |
| Waiting for a bound (section 6.3) | heavy tail: 1 hour wait gives 84% exactly-once success, keys with a guard 94% | the gate assumes a bound and a retention time | Few APIs document a bound, the paper says. |
<!-- /paper -->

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
- The gate answers "failed" only when the tool refuses an action or when its own log is full.
  It never guesses "failed" from silence.
- The unknown rate depends on the outages and downtimes that the generator draws.
  It is not a property of the gate alone.

</details>
