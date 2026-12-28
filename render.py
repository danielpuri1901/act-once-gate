"""Put the tables from results/experiment.json into README.md. With --check: fail if they differ."""
import json, pathlib, statistics, sys

root = pathlib.Path(__file__).parent
r = json.loads((root / "results/experiment.json").read_text())
BUGS = {1: "send before sync", 2: "new key on retry", 3: "timeout reported as failed",
        4: "recovery trusts a damaged record", 5: "retry after retention",
        6: "extra: ignores the in-flight bound"}


def table(head, rows):
    lines = [head, ["---"] * len(head)] + rows
    return "\n".join("| " + " | ".join(str(c) for c in line) + " |" for line in lines)


def pct(part, whole):
    return f"{100 * part / whole:.2f}%"


def secs(x):
    return f"{x * 1000:.3g} ms" if x < 1 else f"{x:.3g} s"


worlds = {"main": "keys honoured", "ignores_keys": "keys ignored", "unbounded": "in-flight bound broken",
          "clock_steps_back": "gate clock steps back"}
many = {m["world"]: m for m in r["many"]}
rows = [[worlds[w], f'{m["seeds"]:,}', f'{m["actions"]:,}', f'{m["fired_once"]:,}',
         f'{m["fired_twice"]:,} (max {m["max_effects"]})', f'{m["lost_failed"]:,}', f'{m["lost_unknown"]:,}',
         f'{m["unknown"]:,} ({pct(m["unknown"], m["actions"])})', f'{m["unknown_fired"]:,}', f'{m["unknown_lost"]:,}']
        for w, m in many.items()]
blocks = {"worlds": table(["tool and network", "seeds", "actions", "fired once", "fired twice", "lost, told failed",
                           "lost, told unknown", "unknown (rate)", "unknown that fired", "unknown that was lost"], rows)}

m = many["main"]
names = ["process_crashes", "power_losses", "damaged_log_tails", "requests_sent", "requests_lost", "acks_lost",
         "redeliveries", "late_commits", "key_replays", "expired_key_arrivals", "refusals", "unfinished",
         "seeds_with_long_blackout"]
blocks["faults"] = table(["in the main world", "count"], [[n.replace("_", " "), f"{m[n]:,}"] for n in names])
blocks["calm"] = (f'{m["seeds_with_long_blackout"]:,} of {m["seeds"]:,} seeds '
                  f'({pct(m["seeds_with_long_blackout"], m["seeds"])}) had an outage or a gate downtime longer than the retention. '
                  f'In all other seeds, {pct(m["calm_unknown"], m["calm_actions"])} of actions ended unknown.')
blocks["speed"] = (f'The {m["seeds"]:,} main seeds took {m["seconds"]:.1f} s on {m["threads"]} threads '
                   f'({m["seeds_per_second"]:,.0f} seeds per second).')

hunt = {(h["bug_number"], h["mode"]): h for h in r["hunt"]}
rows = []
for b, name in BUGS.items():
    for mode in ("swarm", "uniform"):
        h = hunt[b, mode]
        stats = ([f'{h["seeds_median"]:,}', f'{h["seeds_p95"]:,}', f'{h["seeds_worst"]:,}', secs(h["seconds_median"]),
                  secs(h["seconds_p95"]), secs(h["seconds_worst"])] if h["found"] else ["not found"] * 6)
        kind = max(h["first_violation_kinds"].items(), key=lambda kv: kv[1] if kv[0] != "none" else -1)
        rows.append([f"{b}. {name}", "full" if mode == "swarm" else "uniform", f'{h["found"]}/{h["ranges"]}', *stats,
                     kind[0].replace("_", " ") if h["found"] else "-"])
blocks["hunt"] = table(["planted bug", "simulator", "ranges that found it", "seeds median", "seeds p95",
                        "seeds worst", "time median", "time p95", "time worst", "most common violation"], rows)

rows = []
for b, name in [(0, "none, the real gate"), *BUGS.items()]:
    trials = [t for t in r["baseline"] if t["bug_number"] == b]
    found = [t for t in trials if t["found"]]
    limit = hunt[b, "swarm"].get("seconds_median") if b else None
    rows.append([f"{b}. {name}" if b else name, f"{len(found)}/{len(trials)}",
                 secs(statistics.median(t["seconds"] for t in found)) if found else "-",
                 "-" if limit is None else f'{sum(t["seconds"] <= limit for t in found)}/{len(trials)} (within {secs(limit)})',
                 f'{sum(t["episodes"] for t in trials):,}', f'{sum(t["kills"] for t in trials):,}'])
blocks["baseline"] = table(["planted bug", "trials that found it in 60 s", "median time when found",
                            "found in the same time as the simulator", "episodes", "SIGKILLs"], rows)
limit = {b: hunt[b, "swarm"].get("seconds_median") for b in range(1, 6)}
tries = {b: [t for t in r["baseline"] if t["bug_number"] == b and t["found"]] for b in range(1, 6)}
same = all(limit[b] is not None and sum(t["seconds"] <= limit[b] for t in tries[b]) >= 3 for b in limit)
full = all(sum(t["seconds"] <= t["budget_seconds"] for t in tries[b]) >= 3 for b in tries)
fewer = all(hunt[b, "uniform"]["found"] and hunt[b, "swarm"]["found"]
            and hunt[b, "uniform"]["seeds_median"] <= hunt[b, "swarm"]["seeds_median"] for b in limit)
rules = [["a double action in the main world", m["fired_twice"] > 0],
         ["a planted bug never found by the simulator", any(not hunt[b, "swarm"]["found"] for b in limit)],
         ["random faults do as well, same running time", same],
         ["random faults do as well, full 60 seconds", full]]
blocks["verdict"] = table(["failure rule", "happened"], [[name, "yes" if hit else "no"] for name, hit in rules])
blocks["uniform"] = ("The uniform simulator needs no more seeds than the swarm simulator for any of the five bugs." if fewer else
    "Seeds needed, uniform against swarm (median): " + ", ".join(
        f'bug {b}: {hunt[b, "uniform"].get("seeds_median", "not found")} against {hunt[b, "swarm"].get("seeds_median", "not found")}'
        for b in limit) + ".")
blocks["source"] = f'Source: [the run]({r["run"]}), commit `{r["commit"][:7]}`, Zig {r["zig"]}, {r["cpu"]}.'

readme = root / "README.md"
old = text = readme.read_text()
for key, body in blocks.items():
    start, end = f"<!-- {key} -->", f"<!-- /{key} -->"
    head, rest = text.split(start)
    text = head + start + "\n" + body + "\n" + end + rest.split(end)[1]
if "--check" in sys.argv:
    sys.exit(0 if text == old else "README.md does not match results/experiment.json; run python3 render.py")
readme.write_text(text)
