# Hermes Fleet documentation

This directory contains the public developer documentation for Hermes Fleet.

## Source-of-truth hierarchy

Sources of truth for Hermes Fleet, in order of authority:

1. **Current source code** — implemented behavior. The code is the final
   arbiter of what the app actually does.
2. **Current public docs** (this directory) — supported surfaces and behavior
   descriptions, maintained to match the source.
3. **Accepted ADRs** ([`adr/`](adr/)) — durable architectural decisions.
4. **Historical specs and milestone files** — historical context only when
   superseded; never release truth.

The original **Product & Protocol Specification v0.1** is not stored in this
repository; it is retained outside the active repository in the maintainer's
private project authority documents. Its **foundational principles remain
normative** — iPhone as control plane, Hermes machines as compute plane,
stock-Hermes-first integration, permanent gateway provenance,
server-authoritative state, fail-closed routing, reconnect/replay safety, and
direct-to-gateway privacy/security boundaries — but its **feature scope is
superseded**: the current app implements substantially more (Bot Mode,
SOUL/profile management, approvals, cron, memory/project surfaces, Groups,
RoomLink, attachments, reactions, and other Hermes Desktop-parity work) than
the v0.1 document deferred or excluded.

## Start here

- [`architecture.md`](architecture.md) - module boundaries, runtime composition, data flow, and known architectural work
- [`user-guide/`](user-guide/README.md) - end-user guide, one page per area, written to be copied onto the website
- [`website/`](website/README.md) - what the public website's docs are missing or get wrong, and how to update them
- [`features.md`](features.md) - current user-facing and management surfaces
- [`navigation.md`](navigation.md) - top-level destinations, screen ownership, and navigation restoration
- [`groups-tab.md`](groups-tab.md) - Groups destination and room ownership
- [`settings-and-about-tabs.md`](settings-and-about-tabs.md) - Settings and About surfaces
- [`unread-indicators-and-read-state.md`](unread-indicators-and-read-state.md) - device-local conversation read state
- [`universal-login.md`](universal-login.md) - the shared app and connector contract for connecting a phone (ask Hermes for a link, approve the code)
- [`universal-login-app.md`](universal-login-app.md) - how the app implements it: screens, states, diagnosis, simulator testing
- [`gateway-pairing.md`](gateway-pairing.md) - phone enrollment, manual entry, and legacy QR setup
- [`qr-first-onboarding.md`](qr-first-onboarding.md) - first-server onboarding (current flow and the legacy v1 QR route)
- [`Hermes live reporting`](../integrations/hermes-liveops/README.md) - observe Desktop runs across profile backend processes
- [`push-relay-self-host.md`](push-relay-self-host.md) - self-hosting the content-blind push relay (relay service: [`integrations/hermes-push-relay`](../integrations/hermes-push-relay/README.md))
- [`extension-kit.md`](extension-kit.md) - extension-safe kit, App Group and shared keychain capability switch, and maintainer enablement steps
- [`dev-loop.md`](dev-loop.md) - local development loop, focused pull-request preflight, and the merge-queue integration gate
- [`next-build-readiness.md`](next-build-readiness.md) - current development-build handoff, open issue dispositions, and separate physical/release acceptance gates
- [`connection-recovery.md`](connection-recovery.md) - reconnect backoff, history-refetch rules and known limitations
- [`DEVELOPMENT.md`](DEVELOPMENT.md) - short-lived work branches, pull requests, and the `main` merge queue
- [`upstream-proposals/`](upstream-proposals/README.md) - draft upstream Hermes proposals (app-scheme OAuth redirect, signed approvals, pairing tokens, push observer hooks); drafts only, nothing is filed upstream
- [`adr/`](adr/) - architectural decision records

## Historical milestone files

Files with names such as `M*`, `U*`, `R*`, `H*`, `L*`, `F*`, `T*`, and `X*` now live in [`archive/`](archive/README.md) (along with the milestone screenshots, `screenshots-r9/`, and the R11 plan). They are retained as historical references. Five files that source comments or scripts still cite (`L1-fix.md`, `L1-live-dogfood.md`, `M0-foundation.md`, `R10-pocket-parity-ii.md`, `U4-dogfood.md`) keep one-line redirect stubs at their old `docs/` paths.

They are **not current release notes, QA dashboards, visual specifications, or distribution status**. Detailed internal execution logs have been removed from the public documentation surface. Use the current source, this documentation index, and the ADRs for present behavior.

## Documentation standard

Public documentation should:

- describe behavior that is supported by current source
- use synthetic examples instead of maintainer-specific infrastructure
- avoid credentials, private endpoints, personal device details, signing identifiers, and local filesystem paths
- distinguish implemented behavior from accepted future architecture
- avoid treating simulator fixtures as evidence of a live deployment
- keep visual direction separate from protocol and architecture truth

When behavior changes, update the relevant current document and ADR in the same change when practical.

## Release readiness

The versioned physical-device/live-Hermes gate is [`release/RC-ACCEPTANCE-v1.md`](release/RC-ACCEPTANCE-v1.md); begin with `bash scripts/rc_preflight.sh`. Record public-safe results using [`release/RC-EVIDENCE-TEMPLATE.md`](release/RC-EVIDENCE-TEMPLATE.md). These documents do not authorize distribution.

The repository-side release procedure is [`release-preflight.md`](release-preflight.md). Release records for distributed builds (commit + tag per build) live in [`../RELEASES.md`](../RELEASES.md). The draft App Store Connect package is [`release/BETA-METADATA.md`](release/BETA-METADATA.md), and the reviewer environment design is [`release/REVIEWER-ENVIRONMENT.md`](release/REVIEWER-ENVIRONMENT.md). [`release/SYNC-HANDOFF.md`](release/SYNC-HANDOFF.md) is a historical Issue #50 synchronization checklist, not current release status. The dated readiness audit and PR #46 disposition are historical records in [`release/READINESS-AUDIT-2026-09-18.md`](release/READINESS-AUDIT-2026-09-18.md) and [`release/PR-46-REVIEW.md`](release/PR-46-REVIEW.md).

Release environmental UI prerequisites are in [release-live-ui.md](release-live-ui.md).

The completed DEV19 releases are documented in [DEV19 release notes](release/DEV19-RELEASE-NOTES.md),
with [local reproduction instructions](release/DEV19-BUILD.md).
