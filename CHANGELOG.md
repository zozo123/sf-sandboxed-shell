# Changelog

All notable changes to this plugin are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] - 2026-12-08

### Added

- `sandboxed-sf-cli` skill: run `sf` inside an OpenShell sandbox with a gateway minted token.
- OpenShell provider profile for one Salesforce org using OAuth client credentials.
- `sf-login.sh` helper that logs sf in with a JWT shaped alias of the OpenShell placeholder.
- `sfx` wrapper that runs one sf command in the sandbox.
- Mock org end to end tests and a host side leak scan, run in CI.
