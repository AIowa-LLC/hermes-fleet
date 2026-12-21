# Contributing to Hermes Fleet

Hermes Fleet is a native iPhone control plane for user-owned Hermes Agent deployments. Contributions should preserve its direct-to-gateway architecture, explicit trust boundaries, and native iOS behavior.

## Development setup

You will need:

- macOS with Xcode 26.x or 27.x
- Swift 6
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)
- an iOS 26 simulator or compatible device
- [gitleaks](https://github.com/gitleaks/gitleaks) for the full validation gate

Generate the Xcode project from the repository root:

```sh
xcodegen generate
```

`project.yml` is the project source of truth. Do not hand-edit `project.pbxproj`.

## Build and test

```sh
make build
make test
make test-core
make validate
bash scripts/public_safety_guard.sh
gitleaks detect --source . --no-git
```

`make dev-check` is the fast local development loop (static guards, a simulator
build, package tests and the UI suites selected from your diff; see
[`docs/dev-loop.md`](docs/dev-loop.md)). `make validate` generates the project,
builds and runs the unit and core tests. Before opening a pull
request, run the authoritative broad repository/CI validation gate instead:

```sh
make ci        # wraps scripts/c1_ci_validate.sh
```

This covers XcodeGen generation and the drift gate, package tests, hosted unit
tests, simulator UI suites, module-boundary enforcement, the public-safety
residue guard, and gitleaks.

Run focused tests while iterating, then run the broadest relevant validation before opening a pull request.

Live gateway, physical-device, signing, LAN, and tailnet checks are environmental tests. Ordinary contributions must not depend on a maintainer's private infrastructure.

## Pull requests

Keep pull requests focused and explain:

- what changed
- why the change is needed
- user-visible or architectural impact
- validation performed
- known limitations or follow-up work

If `project.yml` changes, include the regenerated Xcode project in the same pull request.

## Privacy and test data

Do not include real credentials, tokens, private endpoints, hostnames, device identifiers, signing identifiers, personal filesystem paths, or private infrastructure details in source, fixtures, screenshots, logs, documentation, or commit messages.

Use clearly synthetic examples and deterministic test doubles.

## Bugs and feature requests

Use the repository issue templates for reproducible bugs and feature proposals. Security vulnerabilities should be reported privately according to `SECURITY.md`, not through a public issue.
