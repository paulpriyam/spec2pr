#!/usr/bin/env python3
"""spec2pr leases: share Gradle, Xcode and devices between features running at the same time.

One machine-wide queue per resource lives in ~/.spec2pr/leases/state.json, so every Claude session,
every repo and every worktree on this laptop sees the same line. Whoever holds a resource uses it;
everyone else waits their turn and is told who is ahead of them.

Resources: `gradle` (one Gradle build at a time: they need ~6 GB each), `xcode` (one xcodebuild),
`device:<serial>` (one feature drives a phone/emulator/simulator at a time; `device:android` and
`device:ios` when the serial is not known).

Usage:
  lease.py run RES --key KEY [--what TEXT] [--max-wait SEC] -- CMD...
        wait for RES, run CMD while holding it, release, exit with CMD's code.
        Exit 75 if still waiting after --max-wait (default 100s, under the Bash tool's 2-minute
        timeout): your place in line is kept for 3 minutes, so run the same command again.
  lease.py acquire RES --key KEY [--what TEXT] [--ttl MIN] [--max-wait SEC]
        hold RES across several commands (e.g. a device for a whole app check). Same waiting rules.
        Expires after --ttl minutes (default 30) unless renewed; `release` when done.
  lease.py renew RES --key KEY [--ttl MIN]
  lease.py release RES --key KEY        (also leaves the queue)
  lease.py status [--json]               who holds what, who waits, for how long
  lease.py bump RES KEY                  move KEY to the front of RES's line (priority; the current
                                         holder is never interrupted, KEY simply goes next)
  lease.py holds RES --key KEY           exit 0 if KEY holds RES (or any device:* when RES is device:*)
  lease.py force-release RES             free RES now (only for a held lease, never a running command)

A holder that runs a command (`run`) is released as soon as its process exits, even if it crashed.
"""
import argparse
import fcntl
import json
import os
import signal
import subprocess
import sys
import time
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path

HOME = Path(os.environ.get("SPEC2PR_HOME", str(Path.home() / ".spec2pr")))
DIR = HOME / "leases"
STATE = DIR / "state.json"
LOCK = DIR / "state.lock"
WAITER_GRACE = 180      # seconds a waiter keeps its place after its process is gone
POLL = 2


def now():
    return time.time()


def iso(t):
    return datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def ago(t):
    s = int(max(0, now() - t))
    return f"{s // 60}m{s % 60:02d}s" if s >= 60 else f"{s}s"


def alive(pid):
    if not pid:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


@contextmanager
def locked():
    DIR.mkdir(parents=True, exist_ok=True)
    with open(LOCK, "a+") as lf:
        fcntl.flock(lf, fcntl.LOCK_EX)
        try:
            try:
                data = json.loads(STATE.read_text())
            except Exception:
                data = {}
            data = data if isinstance(data, dict) else {}
            yield data
            tmp = STATE.with_suffix(".tmp")
            tmp.write_text(json.dumps(data, indent=2))
            os.replace(tmp, STATE)
        finally:
            fcntl.flock(lf, fcntl.LOCK_UN)


def tidy(data):
    """Drop dead holders and waiters that left. Returns nothing; edits data in place."""
    t = now()
    for res in list(data):
        r = data[res]
        h = r.get("holder")
        if h:
            running = alive(h.get("pid")) or alive(h.get("child"))   # child: the command itself
            dead = (h.get("pid") and not running) or (h.get("expires") and h["expires"] < t)
            if dead:
                r.setdefault("log", []).append({"t": iso(t), "ev": "expired" if h.get("expires") else "exited",
                                                "key": h["key"]})
                r["holder"] = None
        r["queue"] = [w for w in r.get("queue", [])
                      if (w.get("pid") and alive(w["pid"])) or t - w.get("seen", 0) < WAITER_GRACE]
        r["log"] = r.get("log", [])[-20:]
        if not r.get("holder") and not r["queue"] and not r["log"]:
            del data[res]


def order(queue):
    return sorted(queue, key=lambda w: (0 if w.get("priority") else 1, w.get("priority") or 0, w.get("joined", 0)))


def try_take(data, res, me):
    """Take RES for `me` if it is free and nobody is ahead. Returns (taken, holder, position, total)."""
    tidy(data)
    r = data.setdefault(res, {"holder": None, "queue": [], "log": []})
    h = r.get("holder")
    if h and h["key"] == me["key"] and not h.get("pid"):
        return True, h, 0, 0                        # held by this feature's `acquire`: `run` goes straight in
    q = r["queue"]
    mine = next((w for w in q if w["key"] == me["key"]), None)
    if mine is None:
        mine = {"key": me["key"], "repo": me.get("repo"), "what": me.get("what"), "joined": now(), "priority": None}
        q.append(mine)
    mine.update(pid=me.get("pid"), seen=now(), what=me.get("what") or mine.get("what"))
    r["queue"] = q = order(q)
    if not h and q[0]["key"] == me["key"]:
        q.pop(0)
        holder = {k: me.get(k) for k in ("key", "repo", "what", "pid", "expires")}
        holder["since"] = now()
        r["holder"] = holder
        r["log"].append({"t": iso(now()), "ev": "took", "key": me["key"], "what": me.get("what")})
        return True, holder, 0, 0
    pos = [w["key"] for w in q].index(me["key"]) + 1
    return False, h, pos, len(q)


def wait_for(res, me, max_wait):
    start, last_note = now(), 0.0
    while True:
        with locked() as data:
            ok, h, pos, total = try_take(data, res, me)
        if ok:
            if now() - start > 3:
                print(f"spec2pr lease: got {res} after {ago(start)}", file=sys.stderr, flush=True)
            return True
        if now() - last_note >= 60 or last_note == 0:
            who = (f"{h['key']} is using it ({h.get('what') or 'no details'}, {ago(h['since'])})"
                   if h else "it is being handed to the next in line")
            print(f"spec2pr lease: waiting for {res}: {who}; you are {pos} of {total} in line.",
                  file=sys.stderr, flush=True)
            last_note = now()
        if now() - start >= max_wait:
            print(f"spec2pr lease: still waiting for {res} after {ago(start)}. Your place in line is kept for "
                  f"{WAITER_GRACE // 60} minutes: run the same command again (or use a longer Bash timeout "
                  f"with --max-wait 540).", file=sys.stderr, flush=True)
            return False
        time.sleep(POLL)


def release(res, key, ev="released"):
    with locked() as data:
        r = data.get(res)
        if not r:
            return
        if r.get("holder") and r["holder"]["key"] == key:
            r["holder"] = None
            r.setdefault("log", []).append({"t": iso(now()), "ev": ev, "key": key})
        r["queue"] = [w for w in r.get("queue", []) if w["key"] != key]
        tidy(data)


def cmd_run(a):
    if not a.cmd:
        sys.exit("lease.py run: give the command after --")
    me = {"key": a.key, "repo": a.repo, "what": a.what or " ".join(a.cmd)[:120], "pid": os.getpid()}
    with locked() as data:
        tidy(data)
        h = (data.get(a.res) or {}).get("holder") or {}
        reentrant = h.get("key") == a.key and not h.get("pid")   # inside this feature's own `acquire`
    if not wait_for(a.res, me, a.max_wait):
        sys.exit(75)
    proc = subprocess.Popen(a.cmd)
    if not reentrant:
        with locked() as data:
            h = (data.get(a.res) or {}).get("holder")
            if h and h["key"] == a.key:
                h["child"] = proc.pid

    def forward(sig, _):
        proc.send_signal(sig)
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, forward)
    code = proc.wait()
    if not reentrant:
        release(a.res, a.key)
    sys.exit(code if code >= 0 else 128 - code)


def cmd_acquire(a):
    me = {"key": a.key, "repo": a.repo, "what": a.what, "pid": None, "expires": now() + a.ttl * 60}
    # While waiting, the queue entry belongs to this process; once held, the lease lives on its TTL.
    waiting = dict(me, pid=os.getpid())
    if not wait_for(a.res, waiting, a.max_wait):
        sys.exit(75)
    with locked() as data:
        h = data[a.res]["holder"]
        h.update(pid=None, expires=now() + a.ttl * 60, what=a.what or h.get("what"))
    print(f"spec2pr lease: {a.key} holds {a.res} for up to {a.ttl} min. Release it with: "
          f"lease.py release {a.res} --key {a.key}", file=sys.stderr)


def cmd_renew(a):
    with locked() as data:
        h = (data.get(a.res) or {}).get("holder")
        if not h or h["key"] != a.key:
            sys.exit(f"lease.py: {a.key} does not hold {a.res}")
        h["expires"] = now() + a.ttl * 60


def cmd_holds(a):
    with locked() as data:
        tidy(data)
        for res, r in data.items():
            h = r.get("holder")
            if h and h["key"] == a.key and (res == a.res or (a.res.startswith("device:") and res.startswith("device:"))):
                sys.exit(0)
    sys.exit(1)


def bump(res, key):
    """Put KEY first in RES's line. Returns (ok, message)."""
    with locked() as data:
        tidy(data)
        r = data.get(res)
        q = (r or {}).get("queue", [])
        w = next((w for w in q if w["key"] == key), None)
        if not w:
            return False, f"{key} is not waiting for {res}"
        w["priority"] = now()
        r["queue"] = order(q)
        r["log"].append({"t": iso(now()), "ev": "bumped", "key": key})
    return True, f"{key} goes next for {res}."


def force_release(res):
    """Free a held lease (never a running command). Returns (ok, message)."""
    with locked() as data:
        tidy(data)
        h = (data.get(res) or {}).get("holder")
        if not h:
            return True, f"{res} is free."
        if h.get("pid") and (alive(h["pid"]) or alive(h.get("child"))):
            return False, (f"{h['key']} is running a command on {res} right now; it is released when that "
                           f"command ends. Use Run next to go after it.")
        data[res]["holder"] = None
        data[res]["log"].append({"t": iso(now()), "ev": "force-released", "key": h["key"]})
    return True, f"Released {res} (was held by {h['key']})."


def cmd_bump(a):
    ok, msg = bump(a.res, a.key)
    print(msg) if ok else sys.exit(f"lease.py: {msg}")


def cmd_force_release(a):
    ok, msg = force_release(a.res)
    print(msg) if ok else sys.exit(f"lease.py: {msg}")


def view():
    with locked() as data:
        tidy(data)
        snap = json.loads(json.dumps(data))
    out = []
    for res, r in sorted(snap.items()):
        h = r.get("holder")
        out.append({
            "resource": res,
            "holder": h and {"key": h["key"], "repo": h.get("repo"), "what": h.get("what"), "since": iso(h["since"]),
                             "for_s": int(now() - h["since"]), "mode": "command" if h.get("pid") else "held",
                             "expires": iso(h["expires"]) if h.get("expires") else None},
            "queue": [{"key": w["key"], "repo": w.get("repo"), "what": w.get("what"), "waiting_s": int(now() - w["joined"]),
                       "priority": bool(w.get("priority"))} for w in r.get("queue", [])],
            "log": r.get("log", [])[-8:],
        })
    return out


def cmd_status(a):
    v = view()
    if a.json:
        print(json.dumps(v, indent=2))
        return
    if not any(r["holder"] or r["queue"] for r in v):
        print("All shared resources are free.")
    for r in v:
        if not (r["holder"] or r["queue"]):
            continue
        h = r["holder"]
        print(f"{r['resource']}: " + (f"{h['key']} ({h['what'] or h['mode']}, {h['for_s'] // 60}m)" if h else "free"))
        for i, w in enumerate(r["queue"], 1):
            print(f"   {i}. {w['key']} waiting {w['waiting_s'] // 60}m{' (priority)' if w['priority'] else ''}"
                  f"{' - ' + w['what'] if w['what'] else ''}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="op", required=True)

    def common(p, key=True):
        p.add_argument("res")
        if key:
            p.add_argument("--key", required=True)
        p.add_argument("--repo", default=os.environ.get("SPEC2PR_REPO"))
        p.add_argument("--what")
        p.add_argument("--max-wait", type=float, default=float(os.environ.get("SPEC2PR_LEASE_MAX_WAIT", 100)))
        p.add_argument("--ttl", type=float, default=30)
        return p

    common(sub.add_parser("run"))
    common(sub.add_parser("acquire"))
    common(sub.add_parser("renew"))
    common(sub.add_parser("release"))
    common(sub.add_parser("holds"))
    p = sub.add_parser("bump")
    p.add_argument("res")
    p.add_argument("key")
    common(sub.add_parser("force-release"), key=False)
    p = sub.add_parser("status")
    p.add_argument("--json", action="store_true")
    argv = sys.argv[1:]
    cmd = []
    if "--" in argv:
        i = argv.index("--")
        argv, cmd = argv[:i], argv[i + 1:]
    a = ap.parse_args(argv)
    a.cmd = cmd
    {"run": cmd_run, "acquire": cmd_acquire, "renew": cmd_renew, "release": lambda a: release(a.res, a.key),
     "holds": cmd_holds, "bump": cmd_bump, "force-release": cmd_force_release, "status": cmd_status}[a.op](a)


if __name__ == "__main__":
    main()
