#!/usr/bin/env python3
"""Aggregate benchmark metrics for firstmate-rm benchmark workers.

For each benchmark task-id, computes:
  - wall-clock duration (spawn -> completed, from herdr meta + status files)
  - active session duration (first -> last message timestamp)
  - token usage (input / output / reasoning / cacheRead / cacheWrite)
  - cost (USD) from the pi session usage records

Usage: rm-bench-metrics.py <task-id> [<task-id> ...]
Prints a Markdown table. If --json, prints JSON.
"""
import json, glob, os, sys, datetime, subprocess

RM_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STATE = os.path.join(RM_ROOT, "state")
META_DIR = os.path.join(STATE, "herdr")
WORKERS_DIR = os.path.join(STATE, "workers")


def parse_ts(ts):
    if ts is None:
        return None
    if isinstance(ts, (int, float)):
        return ts / 1000.0 if ts > 1e12 else ts
    s = str(ts).replace("Z", "+00:00")
    try:
        return datetime.datetime.fromisoformat(s).timestamp()
    except ValueError:
        return None


def session_file(task_id):
    hits = glob.glob(os.path.expanduser(f"~/.pi/agent/sessions/*rm-task-{task_id}--/"))
    if not hits:
        return None
    js = glob.glob(os.path.join(hits[0], f"*_rm-{task_id}.jsonl"))
    return js[0] if js else None


def file_field(path, field):
    if not path or not os.path.isfile(path):
        return None
    for line in open(path):
        if line.startswith(field + "="):
            return line.split("=", 1)[1].rstrip("\n")
    return None


def status_of(task_id):
    st = os.path.join(WORKERS_DIR, task_id + ".status")
    return file_field(st, "status")


def session_metrics(task_id):
    f = session_file(task_id)
    if not f:
        return None
    agg = dict(input=0, output=0, cacheRead=0, cacheWrite=0, reasoning=0)
    cost = dict(input=0.0, output=0.0, cacheRead=0.0, cacheWrite=0.0, total=0.0)
    n_turns = 0
    first = last = None
    model = provider = None
    for line in open(f):
        try:
            d = json.loads(line)
        except ValueError:
            continue
        ts = parse_ts(d.get("timestamp"))
        if ts:
            first = ts if first is None else min(first, ts)
            last = ts if last is None else max(last, ts)
        m = d.get("message", {})
        if m.get("role") == "assistant":
            n_turns += 1
            model = m.get("model") or model
            provider = m.get("provider") or provider
            u = m.get("usage")
            if u:
                for k in ("input", "output", "cacheRead", "cacheWrite", "reasoning"):
                    agg[k] += int(u.get(k) or 0)
                c = u.get("cost") or {}
                for k in ("input", "output", "cacheRead", "cacheWrite", "total"):
                    cost[k] += float(c.get(k) or 0)
    return dict(model=model, provider=provider, turns=n_turns,
                tokens=agg, cost=cost, first=first, last=last,
                active_dur=(last - first) if (first and last) else None)


def main():
    ids = sys.argv[1:]
    as_json = "--json" in ids
    ids = [i for i in ids if i != "--json"]
    rows = []
    for tid in ids:
        m = session_metrics(tid) or {}
        spawn_ts = file_field(os.path.join(META_DIR, tid + ".meta"), "ts")
        done_ts = file_field(os.path.join(WORKERS_DIR, tid + ".status"), "ts")
        spawn = float(spawn_ts) if spawn_ts else None
        done = float(done_ts) if done_ts else None
        status = status_of(tid)
        wall = (done - spawn) if (spawn and done and status == "completed") else None
        rows.append(dict(id=tid, status=status, wall=wall, **m))

    if as_json:
        out = {}
        for r in rows:
            out[r["id"]] = {
                "status": r["status"],
                "wall_min": round(r["wall"] / 60, 1) if r["wall"] else None,
                "active_min": round(r["active_dur"] / 60, 1) if r.get("active_dur") else None,
                "model": r.get("model"), "provider": r.get("provider"),
                "turns": r.get("turns"),
                "tokens": r.get("tokens"),
                "cost_usd": {k: round(v, 4) for k, v in (r.get("cost") or {}).items()},
            }
        print(json.dumps(out, indent=2))
        return

    print("| Worker | Status | Wall (min) | Turns | In tok | Out tok | Reason tok | Cache read | Cost (USD) |")
    print("|---|---|---|---|---|---|---|---|---|")
    for r in rows:
        t = r.get("tokens") or {}
        c = r.get("cost") or {}
        wall = f"{r['wall']/60:.1f}" if r.get("wall") else "-"
        print(f"| {r['id']} | {r['status']} | {wall} | {r.get('turns') or '-'} | "
              f"{t.get('input',0):,} | {t.get('output',0):,} | {t.get('reasoning',0):,} | "
              f"{t.get('cacheRead',0):,} | {c.get('total',0):.4f} |")


if __name__ == "__main__":
    main()
