#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Prepare a throwaway test CA, a supervisor image that trusts it, the sandbox
# image, and a local OpenShell gateway. For CI runners and fresh machines.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(dirname "$here")
work=${WORK:-$here/.work}; mkdir -p "$work/certs"; cd "$work/certs"
gw_ip=$(ip -4 addr show docker0 | awk '/inet /{print $2}' | cut -d/ -f1)
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 2 -subj "/CN=sf-sandboxed-shell test CA" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj "/CN=$gw_ip" 2>/dev/null
printf "subjectAltName=IP:%s,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n" "$gw_ip" > ext.cnf
openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out server.crt -days 2 -extfile ext.cnf 2>/dev/null
cat /etc/ssl/certs/ca-certificates.crt ca.crt > bundle.pem
version=$(openshell --version | awk '{print $2}')
sup=quay.io/ai-openshell/supervisor:$version
docker pull -q "$sup" >/dev/null
cid=$(docker create "$sup"); docker cp "$cid:/etc/ssl/certs/ca-certificates.crt" base.crt >/dev/null; docker rm "$cid" >/dev/null
mkdir -p sup && cat base.crt ca.crt > sup/ca-certificates.crt
printf 'FROM %s\nCOPY ca-certificates.crt /etc/ssl/certs/ca-certificates.crt\n' "$sup" > sup/Dockerfile
docker build -q -t localhost/openshell-supervisor:testca sup >/dev/null
docker build -q -t localhost/sf-sandbox:latest "$root/openshell" >/dev/null
mkdir -p img && cp ca.crt img/test-ca.crt
printf 'FROM localhost/sf-sandbox:latest\nRUN apt-get update -qq && apt-get install -y -qq --no-install-recommends python3 >/dev/null && rm -rf /var/lib/apt/lists/*\nCOPY test-ca.crt /usr/local/share/ca-certificates/test-ca.crt\nRUN update-ca-certificates >/dev/null\n' > img/Dockerfile
docker build -q -t localhost/sf-sandbox:testca img >/dev/null
export OPENSHELL_LOCAL_TLS_DIR=${OPENSHELL_LOCAL_TLS_DIR:-$HOME/.local/state/openshell/tls}; mkdir -p "$OPENSHELL_LOCAL_TLS_DIR"
openshell-gateway generate-certs --output-dir "$OPENSHELL_LOCAL_TLS_DIR" --server-san host.openshell.internal >/dev/null 2>&1
OPENSHELL_SUPERVISOR_IMAGE=localhost/openshell-supervisor:testca SSL_CERT_FILE=$work/certs/bundle.pem \
  nohup openshell-gateway > "$work/gateway.log" 2>&1 &
echo $! > "$work/gateway.pid"
cfg=${XDG_CONFIG_HOME:-$HOME/.config}/openshell/gateways/local/mtls; mkdir -p "$cfg"
cp "$OPENSHELL_LOCAL_TLS_DIR/ca.crt" "$cfg/ca.crt"
cp "$OPENSHELL_LOCAL_TLS_DIR/client/tls.crt" "$OPENSHELL_LOCAL_TLS_DIR/client/tls.key" "$cfg/"
openshell gateway add --local --name local https://127.0.0.1:17670 >/dev/null 2>&1 || true
openshell gateway select local >/dev/null 2>&1 || true
for _ in $(seq 1 30); do openshell status 2>/dev/null | grep -q Connected && break; sleep 1; done
openshell status | grep -E 'Status|Version'
echo "CERT_DIR=$work/certs"
