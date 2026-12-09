#!/usr/bin/env python3
"""Host-side leak search. Reads every access token the mock org ever issued
(minted.txt, host only) and looks for each one, and for the fixed marker
'!REAL.', in the sandbox workload container: process env, cmdline, readable
memory of every process, and the exported container filesystem.
Prints only counts, never a token."""
import os, re, subprocess, sys, tarfile, io
name = sys.argv[1]
import re as _re
if len(sys.argv) > 2:
    # Real org: the host never sees the gateway's token, so match the shape of
    # any access token for this org: the 15 or 18 char org id followed by '!'.
    org = sys.argv[2].encode()
    tokens = []
    needles = [org[:15] + b"!", org + b"!"]
else:
    tokens = [l.strip().encode() for l in open(os.environ.get("MINTED", "mock/minted.txt")) if l.strip()]
    needles = tokens + [b"!REAL."]
cid = subprocess.check_output(["docker", "ps", "-q", "--filter", f"name=^openshell-default--{name}-[0-9a-f-]+$"]).decode().split()[0]
pids = [l.split()[1] for l in subprocess.check_output(["docker", "top", cid, "-eo", "user,pid,comm"]).decode().splitlines()[1:]]
comms = subprocess.check_output(["docker", "top", cid, "-eo", "pid,comm"]).decode().splitlines()[1:]
print(f"workload container {cid[:12]}, {len(pids)} processes: {', '.join(c.split()[1] for c in comms)}")
print(f"searching for {len(tokens)} issued tokens and {len(needles) - len(tokens)} token-shape markers")
hits = {"environ": 0, "cmdline": 0, "memory": 0, "filesystem": 0}
scanned = 0
per = {}
for pid in pids:
    before = hits["memory"]
    for part in ("environ", "cmdline"):
        try:
            data = open(f"/proc/{pid}/{part}", "rb").read()
            hits[part] += sum(data.count(n) for n in needles)
        except OSError:
            pass
    try:
        maps = open(f"/proc/{pid}/maps").read().splitlines()
        with open(f"/proc/{pid}/mem", "rb", 0) as mem:
            for line in maps:
                addr, perms = line.split()[:2]
                if "r" not in perms:
                    continue
                lo, hi = (int(x, 16) for x in addr.split("-"))
                if hi - lo > 1 << 30:
                    continue
                try:
                    mem.seek(lo); chunk = mem.read(hi - lo)
                except (OSError, ValueError, OverflowError):
                    continue
                scanned += len(chunk)
                hits["memory"] += sum(chunk.count(n) for n in needles)
    except OSError:
        pass
    per[pid] = hits["memory"] - before
exp = subprocess.run(["docker", "export", cid], capture_output=True).stdout
with tarfile.open(fileobj=io.BytesIO(exp)) as tf:
    files = 0
    for m in tf.getmembers():
        if m.isfile():
            files += 1
            d = tf.extractfile(m).read()
            hits["filesystem"] += sum(d.count(n) for n in needles)
print(f"scanned {scanned // (1 << 20)} MiB of process memory and {files} files")
comm = dict(c.split()[:2] for c in comms)
for pid, v in per.items():
    print(f"  memory hits in pid {pid} ({comm.get(pid)}): {v}")
for k, v in hits.items():
    print(f"  {k}: {v} hits")
# The OpenShell isolation process (openshell-sandbox, PID 1 in the workload
# container) performs the substitution, so it may hold the token. The workload
# user cannot read its memory or environ. Every other process must be clean.
workload_hits = sum(v for pid, v in per.items() if not comm.get(pid, "").startswith("openshell-sandb"))
other = hits["environ"] + hits["cmdline"] + hits["filesystem"] + workload_hits
print(f"verdict: {'LEAK' if other else 'clean'} (hits outside the isolation process: {other})")
sys.exit(1 if other else 0)
