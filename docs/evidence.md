# Salesforce in an OpenShell sandbox: spike evidence

Run on the box, Dec 8, 2026 8:41 PM PT. OpenShell 0.1.12 (gateway, Docker driver, supervisor quay.io/ai-openshell/supervisor:0.1.12), Docker 28.5.2, Salesforce CLI @salesforce/cli 2.160.6 (sfdx-core 9.4.6, plugin-auth), node 22.21.1, sandbox image Ubuntu 24.04.

No token value appears in this file or in any script output. Token identities are shown as sha256 prefixes (mock) or as counts.

## Result

| Check | Mock org | Real Developer Edition org |
|---|---|---|
| Gateway mints the token (client credentials, no expires_in in the response) | pass | pass |
| Sandbox env holds only a placeholder | pass | pass |
| curl with the raw placeholder reaches the org with the real token | pass (200) | pass (200, /services/oauth2/userinfo) |
| sf org login access-token with the raw placeholder | rejected by sf | rejected by sf |
| sf org login access-token with a JWT-shaped alias | pass | pass |
| sf org display, sf data query, sf api request through the stored auth | pass | pass (3 Accounts returned) |
| Write outside the run-as user's permissions | n/a | denied by Salesforce (entity type cannot be inserted: Account) |
| Placeholder sent to a second host allowed by policy | 403 credential_endpoint_mismatch | 403 credential_endpoint_mismatch (login.salesforce.com) |
| Token endpoint on the bound host | 403 policy deny rule | 403 policy deny rule |
| Host in no policy | connection refused | connection refused |
| Placeholder in a query parameter | 403 credential_placement_mismatch | not rerun |
| Binary not in the profile (python3) | EACCES | EACCES |
| Real token in sandbox env, cmdline, memory of workload processes, filesystem | 0 hits | 0 hits |
| Rotation with no restart of a running client | pass (new token used within 1 s) | gateway refreshed; running client stayed at HTTP 200 |

## The token shape finding

sfdx-core 9.4.6 `lib/util/sfdc.js`: `matchesAccessToken(v)` is true when `/(00D\w{12,15})![.\w]*/` matches anywhere in the value, or when the value splits on `.` into exactly three segments whose first segment base64 decodes to JSON with `"typ": "JWT"` and whose second decodes to any JSON. plugin-auth `org login access-token` calls it on `SF_ACCESS_TOKEN` and fails with "The access token isn't in the correct format."

* OpenShell's placeholder `openshell:resolve:env:s<64 hex>_SF_ACCESS_TOKEN` fails the check.
* Prefixing it with `00D...!` passes sf but fails closed in OpenShell: the header candidate is no longer exactly a placeholder, so the proxy refuses it ("Credential placeholder could not be resolved"). Measured.
* A header without `"typ":"JWT"` fails sf. Measured on the real org.
* OpenShell 0.1.12 already supports provider aliases `<prefix>OPENSHELL-RESOLVE-ENV-<suffix>` (crates/openshell-core/src/secrets.rs, documented in providers/overview "Clients that parse JWT claims"). The working value is

```
H=$(printf '{"alg":"none","typ":"JWT"}' | base64 -w0 | tr '+/' '-_' | tr -d '=')
SF_ACCESS_TOKEN="$H.e30.OPENSHELL-RESOLVE-ENV-${SF_ACCESS_TOKEN#openshell:resolve:env:}"
```

sf stores that alias (encrypted with its local key) and sends it as `Bearer`; the proxy swaps it for the gateway's token at the pinned host only.

## Mock run

```
== 1. env value shape
SF_ACCESS_TOKEN=openshell:resolve:env:s885d497885f7466ab64376f868d6c329f200d36447567e7e799254edd6e7f124_SF_ACCESS_TOKEN
== 2. curl REST with raw placeholder
limits HTTP 401
== 3. sf with raw placeholder
Error (SfError): The access token isn't in the correct format.
It should follow this pattern: "<org id>!<accesstoken>".
== 4. sf with 00D-prefixed placeholder
Error (AuthCodeUsernameRetrievalError): Could not retrieve the username after successful auth code exchange.
Due to: Credential placeholder could not be resolved
== 5. sf with JWT-shaped alias
Successfully authorized integration@mock.example with org ID 00DMK0000000001EAA
== 6. sf commands through the stored auth
status 0 user integration@mock.example org 00DMK0000000001EAA conn Connected
```

Mock org request log (host side), every API call carried the gateway's token:

```
{"t": "20:30:31", "m": "GET", "path": "/services/oauth2/userinfo", "status": 200, "auth": "real-token:be2cc70f1eb2", "ua
{"t": "20:30:31", "m": "GET", "path": "/services/data/v51.0/sobjects/User/005MK0000000001AAA", "status": 200, "auth": "r
{"t": "20:30:35", "m": "GET", "path": "/services/data/v64.0/limits", "status": 200, "auth": "real-token:be2cc70f1eb2", "
{"t": "20:31:28", "m": "GET", "path": "/services/data/v64.0/limits", "status": 200, "auth": "real-token:be2cc70f1eb2", "
{"t": "20:31:30", "m": "GET", "path": "/services/data/v64.0/limits", "status": 200, "auth": "real-token:be2cc70f1eb2", "
{"t": "20:31:32", "m": "GET", "path": "/services/data/v64.0/limits", "status": 200, "auth": "real-token:be2cc70f1eb2", "
```

Denials:

```
== A. placeholder to a second org host (policy allows the host, profile does not bind the credential)
{"error":"credential_endpoint_mismatch","message":"Credential is not authorized for this request endpoint"}  HTTP 403
== B. placeholder to the token endpoint on the bound host (profile deny rule)
{"error":"policy_denied","policy":"_provider_sfmock","rule":"POST /services/oauth2/token","detail":"POST /services/oauth2/token blocked by deny rule","layer":"l
== C. host not in any policy (login.salesforce.com)
  HTTP 000
  blocked (curl exit 7)
== D. placeholder smuggled into a query parameter on the bound host
{"error":"credential_placement_mismatch","message":"Credential is not authorized for this request location"}  HTTP 403
== E. python3 (not in binaries) to the bound host
  blocked: <urlopen error [Errno 13] Permission denied>
```

Leak search, host side, every token the mock issued plus the marker `!REAL.` (tests/leak_scan.py):

```
workload container 010bc75a0259, 3 processes: openshell-sandb, sleep, node
searching for 4 issued tokens plus the marker
scanned 302 MiB of process memory and 45522 files
  memory hits in pid 46857 (openshell-sandb): 5
  memory hits in pid 46983 (sleep): 0
  memory hits in pid 51437 (node): 0
  environ: 0 hits
  cmdline: 0 hits
  memory: 5 hits
  filesystem: 0 hits
```

The only hits are in the OpenShell isolation process (PID 1 of the workload container), which performs the substitution. The workload user cannot read it: `/proc/1/environ` and `/proc/1/mem` return permission denied for uid 1000. A node client calling the org every second held 0 copies.

Rotation: before `real-token:be2cc70f1eb2`, `openshell provider refresh rotate`, the same node process sent `real-token:e2ff02006e1e` 1 s later.

## Real Developer Edition org

Org: orgfarm-146d211e76-dev-ed.develop.my.salesforce.com (org id 00DgK00000jMdlZUAS).

Setup from the host with sf and the Metadata API (the metadata in salesforce/): External Client App `Sandboxed_Shell` (local, scope Api, client credentials on), Run As user `sandboxed-shell-int.c50db696106c@agentforce.com` on profile "Minimum Access - API Only Integrations" plus permission set `Sandboxed_Shell_Read` (Account read only). Consumer key and secret fetched once through the OAuth Credentials REST resource into `.secrets/` (mode 600); the org setting that allows that was switched back off. Real token shape: `00D` + 15 char org id + `!`, 112 chars, no expires_in.

```
== 1. env value shape
SF_ACCESS_TOKEN=openshell:resolve:env:s64f16d7e87a1c66c4d15be53782c82ccf91f79564fac5e2f44e20917977be79f_SF_ACCESS_TOKEN
== 2. curl REST with the raw placeholder
":-28800000,"updated_at":"2026-12-09T04:35:36Z"}
  HTTP 200

== 3. sf with the raw placeholder
Error (SfError): The access token isn't in the correct format.
== 4. sf with a JWT-shaped alias
Successfully authorized sandboxed-shell-int.c50db696106c@agentforce.com with org ID 00DgK00000jMdlZUAS
== 5. sf commands through the stored auth
  user sandboxed-shell-int.c50db696106c@agentforce.com | org 00DgK00000jMdlZUAS | Connected
Querying Data... done
Total number of records retrieved: 0.
  REST via sf api request: totalSize 0
== 6. write attempt (run-as user has read only Account access)
Error (1): entity type cannot be inserted: Account
```

```
Querying Data... done
┌──────────────────┐
│ NAME             │
├──────────────────┤
│ Acme Robotics    │
│ Globex Analytics │
│ Initech Labs     │
└──────────────────┘
Total number of records retrieved: 3.
0
0
```

(The two trailing zeros are in-sandbox greps for `00DgK00000jMdlZ*!` across all process env and all files.)

Denials:

```
== A. placeholder to a second Salesforce host (login.salesforce.com, allowed by policy, not bound to the credential)
{"error":"credential_endpoint_mismatch","message":"Credential is not authorized for this request endpoint"}  HTTP 403
== B. placeholder to the token endpoint on the bound host
  HTTP 403 (deny rule)
== C. host not in any policy (another org's My Domain)
  HTTP 000
  blocked (curl exit 7)
== D. python3, not in the profile binaries, to the bound host
  blocked: <urlopen error [Errno 13] Permission denied>
```

Leak search on the host for the org's token shape (the 15 character org id followed by `!`) with two node clients calling the org:

```
workload container c4777d65e87e, 4 processes: openshell-sandb, sleep, node, node
searching for 0 issued tokens and 2 token-shape markers
scanned 551 MiB of process memory and 45522 files
  memory hits in pid 63253 (openshell-sandb): 0
  memory hits in pid 63399 (sleep): 0
  memory hits in pid 65276 (node): 0
  memory hits in pid 66415 (node): 0
  environ: 0 hits
  cmdline: 0 hits
  memory: 0 hits
  filesystem: 0 hits
```

Positive control, same needle and memory reader on a host process that holds a real token: `positive control: host process 66775 holding a real token, needle hits: 4`.

## Limits found

* Binary scope is node: sf is a node script, so any node program in the sandbox can use the credential at the pinned host.
* Profiles own the token URL. There is no variable for the My Domain, so each org needs its own imported profile copy.
* Salesforce sends no expires_in for client credentials; the profile's max_lifetime sets the cadence.
* sf telemetry (dc.services.visualstudio.com) and a site probe (my.site.com) are denied by default; set SF_DISABLE_TELEMETRY=true.
* After a manual rotate, one request still used the previous token (mock log 20:30:12) before the sandbox synced.

## Reproduce

Mock org: `tests/setup-ci.sh` then `tests/e2e-mock.sh` (this is what CI runs). Real org: follow `docs/guide.md`, then `docs/demo.sh`.
