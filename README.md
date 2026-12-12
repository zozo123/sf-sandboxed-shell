# sf-sandboxed-shell

Run the Salesforce CLI (`sf`) for an AI coding agent inside an
[NVIDIA OpenShell](https://github.com/ai-openshell/openshell) sandbox. Your agent gets a working
`sf`, but the real access token stays outside the sandbox: the sandbox sees only a placeholder,
and the leak scan found the token in none of its environment, command lines, memory or files
([Evidence](#evidence)). Any `node` program in the sandbox can still use the org's API with the
integration user's permissions ([Limits](#limits)).

Maintained by [Yossi Eliaz](https://github.com/zozo123) · [Collected works](https://zozo123.github.io/) ·
For shell commands in general from Claude Code or Snowflake CoCo CLI, see
[sandboxed-shell](https://github.com/zozo123/sandboxed-shell).

[![ci](https://github.com/zozo123/sf-sandboxed-shell/actions/workflows/ci.yml/badge.svg)](https://github.com/zozo123/sf-sandboxed-shell/actions/workflows/ci.yml)

```
agent ─ sf (node) ─ OpenShell proxy ──(real token)──▶ acme.my.salesforce.com
           │              ▲
   placeholder only       └── gateway mints tokens with an External Client App
```

* The **gateway** holds the External Client App's consumer secret and mints access
  tokens with the OAuth client credentials flow.
* The **sandbox** sees `SF_ACCESS_TOKEN` as a placeholder. The proxy swaps in the real
  token only for `node` talking to your org's My Domain, on `/services/data/**` and
  `/services/oauth2/userinfo`.
* The sandbox can't call the token endpoint, can't send the placeholder anywhere else,
  and other programs (`python3`) can't reach the org.

## What's here

| Path | What |
|---|---|
| `skills/sandboxed-sf-cli/` | Agent skill, `sf-login.sh` and the `sfx` wrapper |
| `openshell/` | Provider profile template and sandbox image |
| `salesforce/` | External Client App and permission set metadata |
| `docs/guide.md` | Setup, about 20 minutes |
| `docs/demo.sh`, `docs/demo.cast` | Terminal demo against a real Developer Edition org |
| `docs/evidence.md` | Full test results |
| `tests/` | Mock org, profile lint, end to end test, host side leak scan |

Install as a Claude Code plugin with `/plugin marketplace add zozo123/sf-sandboxed-shell`,
then follow the [guide](docs/guide.md). Watch the demo with
`asciinema play docs/demo.cast`.

## Evidence

Tested Dec 8, 2026 with OpenShell 0.1.12, Salesforce CLI 2.160.6 and a real Developer
Edition org. Details in [docs/evidence.md](docs/evidence.md).

| Check | Mock org | Real org |
|---|---|---|
| Gateway mints the token, sandbox env holds only a placeholder | pass | pass |
| `sf org login access-token` with a JWT shaped alias of the placeholder | pass | pass |
| `sf org display`, `sf data query`, `sf api request` | pass | pass |
| Write beyond the integration user's permissions | n/a | denied by Salesforce |
| Placeholder sent to a second allowed host | 403 credential_endpoint_mismatch | 403 credential_endpoint_mismatch |
| Token endpoint from the sandbox | 403 deny rule | 403 deny rule |
| `python3` to the org host | EACCES | EACCES |
| Token in workload env, cmdline, memory or files | 0 hits | 0 hits |
| Rotation under a running client | pass, no restart | pass, no restart |

The leak scan reads every workload process's memory from the host. Its positive control
finds the real token in a host process that holds it.

## Why the alias

`sf org login access-token` only accepts `00D...!` tokens or three part JWTs whose header
says `"typ": "JWT"`. A `00D` prefix breaks OpenShell's exact placeholder match and fails
closed. OpenShell already resolves `<prefix>OPENSHELL-RESOLVE-ENV-<suffix>` aliases, so
`sf-login.sh` sends `header.e30.OPENSHELL-RESOLVE-ENV-<suffix>`, which both accept.

## Limits

* The binary identity is `node`, so any node program in the sandbox can use the credential
  at the pinned host.
* One profile per org, because OpenShell 0.1.12 can't template the My Domain into the token
  URL. Tracked in [openshell#6384](https://github.com/ai-openshell/openshell/issues/6384).
* The token carries the integration user's permissions. Scope them with the permission set.

## License

Apache 2.0
