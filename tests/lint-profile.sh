#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Static checks on the shipped profile and plugin files. No gateway needed.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); cd "$root"
python3 - <<'PY'
import json, re, sys, yaml
p = yaml.safe_load(open("openshell/salesforce.yaml"))
fails = []
def need(cond, msg):
    print(("PASS " if cond else "FAIL ") + msg); cond or fails.append(msg)
cred = p["credentials"][0]
need([c["env_vars"] for c in p["credentials"]] == [["SF_ACCESS_TOKEN"]], "one credential, SF_ACCESS_TOKEN")
need(cred["auth_style"] == "bearer", "bearer auth style")
r = cred["refresh"]
need(r["strategy"] == "oauth2_client_credentials", "gateway mints with client credentials")
need(r["token_url"] == "https://MYDOMAIN.my.salesforce.com/services/oauth2/token", "token URL on the pinned My Domain")
eps = p["endpoints"]
need(len(eps) == 1 and eps[0]["host"] == "MYDOMAIN.my.salesforce.com" and "*" not in eps[0]["host"], "exactly one host, no wildcard")
deny = {d["path"] for d in eps[0].get("deny_rules", [])}
need({"/services/oauth2/token", "/services/oauth2/revoke"} <= deny, "token and revoke paths denied")
allow_paths = {r["allow"]["path"] for r in eps[0].get("rules", [])}
need("/services/oauth2/token" not in allow_paths, "token path never allowed")
need("/usr/local/bin/node" in [b if isinstance(b, str) else b.get("path") for b in p["binaries"]], "node is the sf binary identity")
for f in [".claude-plugin/plugin.json", ".codex-plugin/plugin.json"]:
    j = json.load(open(f)); need(j["name"] == "sf-sandboxed-shell" and j["skills"] == "./skills/", f"{f} valid")
fm = open("skills/sandboxed-sf-cli/SKILL.md").read().split("---")[1]
m = yaml.safe_load(fm)
need(m["name"] == "sandboxed-sf-cli" and "version" in m["metadata"], "SKILL.md frontmatter")
secretish = re.compile(r"00D\w{12,15}!|force://|consumerSecret|[0-9A-F]{64}")
leaks = []
import subprocess
for f in subprocess.check_output(["git", "ls-files"], text=True).split():
    try: s = open(f).read()
    except Exception: continue
    if secretish.search(s) and f != "tests/lint-profile.sh": leaks.append(f)
need(not leaks, f"no token shaped strings in tracked files {leaks}")
sys.exit(1 if fails else 0)
PY
bash -n skills/sandboxed-sf-cli/scripts/sf-login.sh skills/sandboxed-sf-cli/scripts/sfx tests/*.sh docs/*.sh
echo "PASS shell syntax"
