# Guide: the Salesforce CLI in an OpenShell sandbox

This guide sets up one Salesforce org so an agent can run `sf` inside an
[NVIDIA OpenShell](https://github.com/ai-openshell/openshell) sandbox without ever holding a
Salesforce credential. It takes about 20 minutes.

What you get:

* The OpenShell gateway mints access tokens with an External Client App using the OAuth
  client credentials flow. The client secret stays on the gateway.
* The sandbox sees `SF_ACCESS_TOKEN` as a placeholder. The proxy swaps in the real token
  only on requests from `node` to your org's My Domain host.
* Every request runs as one API only integration user with the permissions you grant it.

## 1. Prerequisites

* OpenShell 0.1.12 or later with a running gateway (`openshell status` shows Connected)
  and Docker.
* The Salesforce CLI on your own machine, logged in to the org as an admin
  (`sf org login web --alias admin`). Only the setup steps use this login.
* Your org's My Domain, for example `acme.my.salesforce.com`.

```bash
export SF_MY_DOMAIN=acme.my.salesforce.com
export SF_INSTANCE_URL=https://$SF_MY_DOMAIN
```

## 2. Create the integration user

The client credentials flow runs as one user. Make it an API only user with the
smallest permissions the agent needs.

```bash
profile_id=$(sf data query -o admin --json \
  -q "SELECT Id FROM Profile WHERE Name = 'Minimum Access - API Only Integrations'" \
  | jq -r '.result.records[0].Id')
sf data create record -o admin -s User -v "Username=agent-int@acme.example \
  LastName=Agent Alias=agentint Email=you@example.com ProfileId=$profile_id \
  TimeZoneSidKey=America/Los_Angeles LocaleSidKey=en_US EmailEncodingKey=UTF-8 LanguageLocaleKey=en_US"
```

Then assign the user the **Salesforce API Integration** permission set license in Setup,
under the user's Permission Set License Assignments.

## 3. Deploy the External Client App and permission set

`salesforce/` holds the metadata. Put your integration username in the policy file,
then deploy.

```bash
sed -i 's/INTEGRATION_USERNAME/agent-int@acme.example/' \
  salesforce/force-app/main/default/extlClntAppOauthPolicies/*.xml
cd salesforce
sf project deploy start -o admin -d force-app/main/default/externalClientApps \
  -d force-app/main/default/extlClntAppOauthSettings \
  -d force-app/main/default/extlClntAppGlobalOauthSets \
  -d force-app/main/default/permissionsets
sf project deploy start -o admin -d force-app/main/default/extlClntAppOauthPolicies
sf org assign permset -o admin -n Sandboxed_Shell_Read -b agent-int@acme.example
cd ..
```

`Sandboxed_Shell_Read` grants read on Account only. Edit it to fit your agent.

## 4. Save the consumer key and secret

In Setup, open **External Client App Manager**, then **Sandboxed Shell**, **Settings**,
**OAuth Settings**, **Consumer Key and Secret**. Save both values to files only you can
read. Do not paste them into a terminal that is being recorded or shared.

```bash
mkdir -p .secrets && chmod 700 .secrets
umask 077
cat > .secrets/client_id      # paste the consumer key, then Ctrl-D
cat > .secrets/client_secret  # paste the consumer secret, then Ctrl-D
```

## 5. Register the provider with OpenShell

```bash
sed "s/MYDOMAIN.my.salesforce.com/$SF_MY_DOMAIN/g; s/^id: salesforce$/id: salesforce-acme/" \
  openshell/salesforce.yaml > /tmp/salesforce-acme.yaml
openshell profile lint -f /tmp/salesforce-acme.yaml
openshell profile import -f /tmp/salesforce-acme.yaml

SF_ACCESS_TOKEN=pending openshell provider create --name sf-acme --type salesforce-acme \
  --credential SF_ACCESS_TOKEN
SF_CLIENT_SECRET=$(cat .secrets/client_secret) openshell provider refresh configure sf-acme \
  --credential-key SF_ACCESS_TOKEN --strategy oauth2-client-credentials \
  --material client_id="$(cat .secrets/client_id)" --secret-material-env client_secret=SF_CLIENT_SECRET
openshell provider refresh rotate sf-acme --credential-key SF_ACCESS_TOKEN
```

The last command should report a refresh. Salesforce does not return `expires_in` for
this flow, so the gateway refreshes on the profile's `max_lifetime` (one hour).

## 6. Start a sandbox and log sf in

```bash
docker build -t localhost/sf-sandbox:latest openshell
openshell sandbox create --name sf --from localhost/sf-sandbox:latest --provider sf-acme \
  --no-auto-providers --no-tty --detach -- sleep infinity
openshell sandbox exec -n sf --no-tty -- env SF_INSTANCE_URL=$SF_INSTANCE_URL \
  bash -s < skills/sandboxed-sf-cli/scripts/sf-login.sh
```

`sf-login.sh` wraps the placeholder in a JWT shaped alias, because `sf org login
access-token` rejects any value that is not a `00D...!` token or a three part JWT with
`"typ": "JWT"`. OpenShell resolves the alias like the placeholder.

## 7. Use it

```bash
export SF_SANDBOX=sf
skills/sandboxed-sf-cli/scripts/sfx data query -q "SELECT Name FROM Account LIMIT 5"
skills/sandboxed-sf-cli/scripts/sfx org display
```

To let a coding agent do this, install the plugin (`/plugin marketplace add
zozo123/sf-sandboxed-shell` in Claude Code) and give it `SF_SANDBOX` and
`SF_INSTANCE_URL`.

## 8. Check the boundary

```bash
ex() { openshell sandbox exec -n sf --no-tty -- bash -c "$1"; }
ex 'printenv SF_ACCESS_TOKEN'                                  # openshell:resolve:env:...
ex "curl -s -X POST -d grant_type=client_credentials $SF_INSTANCE_URL/services/oauth2/token"  # policy_denied
ex "python3 -c 'import urllib.request; urllib.request.urlopen(\"$SF_INSTANCE_URL\")'"           # not allowed
```

A placeholder sent to any other host, even one you later allow, returns
`403 credential_endpoint_mismatch`.

## Limits

* The binary identity is `node`, not `sf`. Any node program in the sandbox can use the
  credential at the pinned host. Keep untrusted node packages out of the image.
* The token has the integration user's permissions for its whole lifetime. Scope the
  permission set, not the agent prompt.
* One profile pins one org. Add a profile per org.
* OpenShell 0.1.12 templates only `tenant_id` and GitHub `installation_id` in a token
  URL, so the My Domain is written into the profile. See
  [OpenShell issue 6384](https://github.com/ai-openshell/openshell/issues/6384).

## Clean up

```bash
openshell sandbox delete sf
openshell provider delete sf-acme
openshell profile delete salesforce-acme
```

Then deactivate the integration user and delete the External Client App in Setup.
