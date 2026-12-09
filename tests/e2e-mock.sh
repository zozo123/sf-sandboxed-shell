#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# End to end test against a mock Salesforce org. Needs a running OpenShell
# gateway whose supervisor image and SSL_CERT_FILE trust CERT_DIR/ca.crt
# (tests/setup-ci.sh does that), Docker, and sudo for the host side leak scan.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(dirname "$here")
CERT_DIR=${CERT_DIR:-$here/.work/certs}
IMAGE=${IMAGE:-localhost/sf-sandbox:testca}
run=$(mktemp -d); trap 'cleanup' EXIT
id=t$RANDOM; sb=sfmock-$id; prov=sfmock-$id; prof=salesforce-mock-$id
gw_ip=$(ip -4 addr show docker0 | awk '/inet /{print $2}' | cut -d/ -f1)
port=18443; other=19443; inst=https://$gw_ip:$port
pass=0; fail=0
ok()  { echo "PASS $*"; pass=$((pass+1)); }
bad() { echo "FAIL $*"; fail=$((fail+1)); }
check() { local name=$1 want=$2 got=$3; if grep -q -- "$want" <<<"$got"; then ok "$name"; else bad "$name: wanted '$want', got: $(head -c 300 <<<"$got")"; fi; }
cleanup() {
  openshell sandbox delete "$sb" >/dev/null 2>&1 || true
  openshell provider delete "$prov" >/dev/null 2>&1 || true
  openshell profile delete "$prof" >/dev/null 2>&1 || true
  kill "${m1:-}" "${m2:-}" 2>/dev/null || true
  rm -rf "$run"
}
umask 077; secret=$(openssl rand -hex 20)
export MOCK_CERT=$CERT_DIR/server.crt MOCK_KEY=$CERT_DIR/server.key MOCK_PUBLIC_HOST=$gw_ip MOCK_STATE_DIR=$run
MOCK_PORT=$port MOCK_CLIENT_SECRET=$secret python3 "$here/mock_sf.py" > "$run/m1.out" 2>&1 & m1=$!
MOCK_PORT=$other MOCK_CLIENT_SECRET=unused python3 "$here/mock_sf.py" > "$run/m2.out" 2>&1 & m2=$!
sleep 1

# The shipped profile, pointed at the mock: same rules, host and port swapped.
python3 - "$root/openshell/salesforce.yaml" "$run/profile.yaml" "$prof" "$gw_ip" "$port" <<'PY'
import sys
src, dst, pid, ip, port = sys.argv[1:]
s = open(src).read()
s = s.replace("https://MYDOMAIN.my.salesforce.com/", f"https://{ip}:{port}/")
s = s.replace("  - host: MYDOMAIN.my.salesforce.com\n    port: 443\n", f"  - host: {ip}\n    port: {port}\n    allowed_ips: [\"{ip}\"]\n")
s = s.replace("id: salesforce\n", f"id: {pid}\n")
assert "MYDOMAIN" not in s.split("\nid:")[1]
open(dst, "w").write(s)
PY
check "shipped profile lints" "lint passed" "$(openshell profile lint -f "$root/openshell/salesforce.yaml" 2>&1)"
openshell profile import -f "$run/profile.yaml" >/dev/null
SF_ACCESS_TOKEN=pending openshell provider create --name "$prov" --type "$prof" --credential SF_ACCESS_TOKEN >/dev/null
MOCK_SECRET=$secret openshell provider refresh configure "$prov" --credential-key SF_ACCESS_TOKEN \
  --strategy oauth2-client-credentials --material client_id=mock-client-id --secret-material-env client_secret=MOCK_SECRET >/dev/null
check "gateway mints the token" "refreshed" "$(openshell provider refresh rotate "$prov" --credential-key SF_ACCESS_TOKEN 2>&1)"
openshell sandbox create --name "$sb" --from "$IMAGE" --provider "$prov" --no-auto-providers --no-tty --detach -- sleep infinity >/dev/null 2>&1
ex() { openshell sandbox exec -n "$sb" --no-tty -- "$@" 2>&1 || true; }

check "sandbox env holds a placeholder" "^openshell:resolve:env:" "$(ex printenv SF_ACCESS_TOKEN)"
check "curl with placeholder reaches the org" "^200$" "$(ex bash -c "curl -s -o /dev/null -w '%{http_code}' -H \"Authorization: Bearer \$SF_ACCESS_TOKEN\" $inst/services/data/v64.0/limits")"
check "sf rejects the raw placeholder" "isn't in the correct format" "$(ex bash -c "sf org login access-token --instance-url $inst --no-prompt")"
check "sf logs in with the JWT-shaped alias" "Successfully authorized" "$(ex env SF_INSTANCE_URL=$inst bash -s < "$root/skills/sandboxed-sf-cli/scripts/sf-login.sh")"
check "sf api request works through stored auth" "DailyApiRequests" "$(ex sf api request rest /services/data/v64.0/limits)"
check "sf org display is Connected" "Connected" "$(ex sf org display --json)"
openshell policy update "$sb" --add-endpoint "$gw_ip:$other:full:rest:enforce:allowed-ip=$gw_ip" --binary /usr/bin/curl --wait >/dev/null 2>&1
check "placeholder to a second host is refused" "credential_endpoint_mismatch" "$(ex bash -c "curl -s -H \"Authorization: Bearer \$SF_ACCESS_TOKEN\" https://$gw_ip:$other/services/data/v64.0/limits")"
check "token endpoint is denied in the sandbox" "policy_denied" "$(ex bash -c "curl -s -X POST -d grant_type=client_credentials $inst/services/oauth2/token")"
check "placeholder in a query string is refused" "credential_placement_mismatch" "$(ex bash -c "curl -s \"$inst/services/data/v64.0/query?q=\$SF_ACCESS_TOKEN\"")"
check "python3 is not allowed to reach the org" "Permission denied" "$(ex python3 -c "import urllib.request;urllib.request.urlopen('$inst/services/data')")"
check "nothing reached the second org" "^0$" "$(grep -c "\"auth\": \"PLACEHOLDER\|$other" "$run/requests.log" || true)"

# A long running client keeps calling the org; rotate under it.
ex bash -c "H=\$(printf '{\"alg\":\"none\",\"typ\":\"JWT\"}'|base64 -w0|tr '+/' '-_'|tr -d =); T=\"\$H.e30.OPENSHELL-RESOLVE-ENV-\${SF_ACCESS_TOKEN#openshell:resolve:env:}\"; nohup node -e 'const t=process.argv[1];setInterval(async()=>{try{const r=await fetch(\"$inst/services/data/v64.0/limits\",{headers:{Authorization:\"Bearer \"+t}});await r.text()}catch(e){}},500);setTimeout(()=>process.exit(0),60000)' \"\$T\" >/dev/null 2>&1 &" >/dev/null
sleep 3
openshell provider refresh rotate "$prov" --credential-key SF_ACCESS_TOKEN >/dev/null
new=$(grep token-endpoint-ok "$run/requests.log" | tail -1 | python3 -c 'import json,sys;print(json.load(sys.stdin)["auth"].split(":")[1])')
seen=0; for _ in $(seq 1 20); do grep -q "real-token:$new" "$run/requests.log" && { seen=1; break; }; sleep 1; done
if [ $seen = 1 ]; then ok "running client uses the rotated token without restart"; else bad "rotation: $new never seen; hashes: $(grep -o 'real-token:[0-9a-f]*' "$run/requests.log" | sort | uniq -c | tr '\n' ' ')"; fi

scan=$(MINTED=$run/minted.txt sudo -E python3 "$here/leak_scan.py" "$sb" 2>&1 || true)
echo "$scan" | sed 's/^/    /'
check "no token outside the isolation process" "verdict: clean" "$scan"

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
