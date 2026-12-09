#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Terminal demo. Assumes guide steps 1 to 5 are done: an OpenShell provider
# named $PROVIDER exists for the org at $SF_INSTANCE_URL. Prints no secrets.
# Record with: asciinema rec -c "docs/demo.sh" demo.cast
set -euo pipefail
cd "$(dirname "$0")/.."
: "${PROVIDER:?set PROVIDER}" "${SF_INSTANCE_URL:?set SF_INSTANCE_URL}"
SB=${SB:-sf-demo}; IMAGE=${IMAGE:-localhost/sf-sandbox:latest}
say() { printf '\n\033[1;36m# %s\033[0m\n' "$*"; sleep 1.2; }
run() { printf '\033[1;32m$\033[0m %s\n' "$*"; eval "$@" || true; sleep 1.5; }
ex() { openshell sandbox exec -n "$SB" --no-tty -- bash -c "$1" 2>&1 || true; }
short() { sed -E 's/(openshell:resolve:env:s[0-9a-f]{8})[0-9a-f]+/\1.../'; }

say "The gateway holds the Salesforce client secret and mints tokens"
run "openshell provider get $PROVIDER | grep -E 'Name|Type|Credential'"

say "Start a sandbox with the provider attached"
run "openshell sandbox create --name $SB --from $IMAGE --provider $PROVIDER --no-auto-providers --no-tty --detach -- sleep infinity >/dev/null 2>&1 && echo created $SB"

say "Inside, SF_ACCESS_TOKEN is only a placeholder"
run "openshell sandbox exec -n $SB --no-tty -- printenv SF_ACCESS_TOKEN | short"

say "Log sf in with a JWT shaped alias of the placeholder"
run "openshell sandbox exec -n $SB --no-tty -- env SF_INSTANCE_URL=$SF_INSTANCE_URL bash -s < skills/sandboxed-sf-cli/scripts/sf-login.sh"

say "Real queries work: the proxy injects the token at this org only"
run "SF_SANDBOX=$SB skills/sandboxed-sf-cli/scripts/sfx data query -q 'SELECT Name FROM Account ORDER BY Name'"

say "The sandbox cannot mint its own token"
run "ex \"curl -s -X POST -d grant_type=client_credentials $SF_INSTANCE_URL/services/oauth2/token\" | head -c 160; echo"

say "Other programs cannot reach the org"
run "ex \"python3 -c 'import urllib.request; urllib.request.urlopen(\\\"$SF_INSTANCE_URL/services/data\\\")'\" | tail -1"

say "Writes beyond the integration user's permissions fail in Salesforce"
run "SF_SANDBOX=$SB skills/sandboxed-sf-cli/scripts/sfx data create record -s Account -v Name=Demo 2>&1 | grep -iE 'error|cannot' | head -2"

say "Clean up"
run "openshell sandbox delete $SB >/dev/null 2>&1 && echo deleted $SB"
