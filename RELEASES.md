# Hermes Fleet release records

Distributed builds (internal dogfood, external TestFlight, or App Store) should
map to one source commit and one tag. The Build 90 record below retains its
source-to-archive attestation and tag limitations rather than asserting a
proven link that the retained evidence cannot establish.

## 0.2.0 (104) — in preparation, not yet recorded

- Source: `main` at `d1c8a8b` (#245 sets the build number). Not yet uploaded at
  the time of writing; add the upload date and TestFlight group from App Store
  Connect once it is.
- First build to carry #228 to #244: `/new` always opens a clean chat (#232),
  long chats open from their latest page with **Load earlier** (#231, avoids
  #238), hands-free voice (#234), one-tap voice and tool risk badges (#236),
  CarPlay voice and switching (#235, #237; iOS 26.4), the speed batch with a
  25-second background socket grace when App Lock is off (#239), push code
  (#240; not offered, no relay URL is set), camera, scan and voice-note
  attachments (#241), search across gateways (#242), the Fleet status widget
  (#243), and the SSH Terminal with the shared App Group on (#244).
- Release notes for users: [`docs/user-guide/`](docs/user-guide/README.md).

## 0.2.0 (99) to 0.2.0 (103) — records missing

- Build 103 is tagged `testflight-0.2.0-build103` at
  `79a58eb3b96edae4bbec1231f527431e60941ddc` (#227, 2026-11-02) and is the
  current public TestFlight build. It includes OAuth sign-in (#201), the Inbox
  and local approval notifications (#209), session reliability (#208), the
  reconnect probe (#222), and the refinement phases (#224 to #227: Liquid
  Glass, fleet-first home, curated themes and app icons, the first-run trust
  statement).
- Builds 99 to 102 were distributed for testing but have no record here. App
  Store Connect's TestFlight build history is the source for their upload
  dates and tester groups; copy those in from there. No archive hashes were
  kept for these builds, so none are listed.

## 0.1.0 (19) — Hermes Fleet Dev / DEV19

- Identity: `com.aiowa.hermesfleet.dev`, version `0.1.0`, build `19`.
- Source SHA: `38867cb3e96220f97202ecf7e64dc872e0e05f12`, branch
  `release/dev19-dev-19`.
- Distribution: processed by Apple and verified **Testing** in the internal
  **AIowa Dev** TestFlight group on **2026-10-17**, as confirmed by the release owner
  during repository reconciliation. This is not a fresh App Store Connect readback.
- Retained IPA: 15,836,556 bytes; SHA-256
  `6622ec731df543815ec3bd1dd1382732d066cae5d4f76223e3d2f2ba261c10f3`.
  Reconciliation checked the retained archive's Dev identity, version, build and
  embedded source SHA. The phone and Watch defaults now both record build 19.
- The source descends directly from the production release source and adds only
  the Dev Watch bridge handling for `ConversationError.sessionTooLongToReload`.
  Keychain, cache, URL scheme and bundle identities remain isolated from production.

## 0.2.0 (98) — DEV19 public TestFlight

- Distribution: Apple validation completed; verified **Testing** in the public
  **Beta Crew** TestFlight group on **2026-10-18**, as confirmed by the release owner
  during repository reconciliation. This is not a fresh App Store Connect readback.
- Public TestFlight: [Join Hermes Fleet](https://testflight.apple.com/join/SRp1Z7Sb).
- Source SHA: `250e3ec232cc0187bb55019a769bb6ed69158d9e` (local branch
  `release/dev19-0.2.0-98`). Baseline DEV18
  `3ff41b79d10ea35ef9af4dda26d46a3c6b99725f`.
- Identity: `com.aiowa.hermesfleet`, version `0.2.0`, build `98`. This is a separate
  app identity and counter from Hermes Fleet Dev build 19.
- Exported IPA: 20,281,022 bytes; SHA-256
  `fc73f5be15430c183f37cf4b874b1037efe5e310f7d37af15df0252c1b39d76b`. Export method
  `app-store-connect` (not TestFlight Internal Only); App Store profile, no device list,
  `get-task-allow` disabled; `ITSAppUsesNonExemptEncryption=false`; privacy manifest
  present and verified.
- Archive file-tree SHA-256: `4423d45ae13ce673e3951e995adc44d5364ddb58cd93763a9055b147d004ea3b`.
- Release preflight at the exact SHA: archive content, distribution export, exported-IPA
  inspection, and privacy validation PASS. Apple validation was subsequently completed, as confirmed above.
- Historical gates recorded at the release SHA (not reconciliation validation): `scripts/c1_ci_validate.sh` PASS (static; packages FleetCore
  767+21, FleetNetworking 763, FleetPersistence 64, FleetSecurity 60, FleetClientKit 52,
  FleetWatchKit 96; hosted unit bundle 1,296; UI matrix 62 suites / 325 tests, 0
  failures); public safety guard PASS; gitleaks no leaks.
- What changed and known limitations: `docs/release/DEV19-RELEASE-NOTES.md`.
- Not established by these release records: physical-device acceptance, live-gateway acceptance (including a real
  >20k-message chat), and the DEV18→98 on-device upgrade. Simulator results are not
  real-device acceptance.

## 0.2.0 (97)

- Distribution: Internal TestFlight only, through the existing `AIowa` internal group.
  App Store Connect reports `VALID` / `IN_BETA_TESTING`; the build is not assigned to
  external groups (`READY_FOR_BETA_SUBMISSION`), and no App Store production
  submission was made.
- Uploaded: 2026-10-03T01:14:17-07:00. App Store Connect Delivery UUID:
  `e5fab067-cd7a-4a85-b257-7e1581816f57`.
- Git SHA: `cd4e5513c6daf891bc96190719ef14159d9bfd2e` (main; metadata PR #173).
- Tag: `testflight-0.2.0-build97`.
- Exported IPA: 18,648,628 bytes; SHA-256
  `b55a666cbfcd870959ee68fa63dd0f7420e7aadc7a369a5a0280e363e4dd1018`.
- Release preflight at the exact SHA passed Release archive, signed export, IPA
  inspection, privacy validation, and credentialed Apple validation.
  `ITSAppUsesNonExemptEncryption` is `false` in the archive and in ASC.
- CI: pre-metadata integration matrix `37089535218`; metadata PR checks
  `37100572121`; protected merge-group CI `37103431248`; post-merge main CI
  `37104437236` (successful retry after one nondeterministic cache-fixture test).
- What to Test: scheduled-refresh cancellation/stale results; pinned drawer
  navigation; swipe colors, confirmation, and undo; App Lock app-switcher shielding;
  draft preservation and the 96→97 upgrade. Ambiguous legacy drafts remain retained.
- Known limitations: #82 remains open; excluded PR #166 was not merged. #62 remains
  open (HTTP warning copy). This is an internal-only build; physical TestFlight
  upgrade acceptance is pending and live-gateway acceptance was not run. No external
  RC acceptance is claimed.

## 0.2.0 (90)

- Public TestFlight availability reported by Tony on 2026-09-26.
- Recorded source snapshot: `dbb3fb9450b72a177100ac758950777649431353`,
  branch `fix/build-87-feedback`; clean build-checkout state matched the remote
  snapshot in the read-only release inspection.
- Retained archive: application version `0.2.0`, build `90`.
- Retained exported IPA SHA-256:
  `5ffe36436f1e596df0a06276ce0d2a653b24dc9b5df03fc3d498cd4ec3fb88c5`.
- Retained upload evidence reports success and valid processing. Its captured
  App Store Connect readback confirms internal distribution and predates public
  promotion; public availability is the owner's report, not a fresh API claim.
- Source-to-archive limitation: a build-time SHA attestation was not independently
  located. The clean source snapshot and archive/upload evidence are recorded
  separately; no cryptographically proven source-to-IPA claim is made.
- Source tag: not created by this reconciliation. Existing release tags and the
  distributed archive remain unchanged.
- Repository integration: PR #57 starts from the recorded Build 90 snapshot but
  carries a later inline-image scroll correction in `ConversationView.swift`,
  an associated UI-test harness repair, and CI capacity changes. These are new
  integration changes; they do not modify the distributed Build 90 archive,
  existing release tags, or TestFlight availability. Required PR and merge
  checks, including the group-history regression, determine acceptance of the
  repository candidate. Any later distributed binary needs its own build number
  and source record.

## 0.2.0 (86)

- First external TestFlight candidate
- Submitted: 2026-09-23
- Git SHA: bd94272552bf1751b464535f1b6043b90e36d059
- Tag: testflight-0.2.0-build86
- External group: Beta Crew
- Status at time of documentation: Waiting for Review

## Build numbering and provenance

**Build numbers are counters, not lineage.**

Before 2026-09-24 the project ran two independent lines that shared one App Store
Connect build-number counter:

- **`main` — the stable line.** Build 86 was archived, exported, and uploaded from this
  line, from the repository-root worktree at commit `bd94272…` (tag
  `testflight-0.2.0-build86`). Provenance: `build/release-preflight/bd94272…/export/`
  holds the exact shipped IPA (14,711,724 bytes, sha256
  `3db1d4abd9beaca5691580a3c74489718087bd178cab0782a56a383c59b9122b`; ASC Delivery UUID
  `99e13de9…`), and its archive dSYMs compile from the repository root with none of the
  dogfood-only sources. The dogfood UI work was never on this line, so the first external
  beta shipped the stable surface by explicit choice (2026-09-23: "get the current main
  onto the External TF since the existing features are confirmed working").
- **`dogfood/build-41-integration` — the internal dogfood line** (builds 41–85), forked
  from `d0f607b` (2026-09-15) and developed in parallel. Its build 85 was uploaded first
  and occupied that number, which is why the stable line's external submission was
  bumped 85 → 86.

The main-branch baseline arrived via a squash merge, so it is a distinct commit from the
shipped one; the exact shipped commit remains `bd94272…` (tag `testflight-0.2.0-build86`).

PR #54 did not land on 2026-09-24; it remained open with a recorded group-history
regression. On 2026-09-26 PR #56 landed the CI-only Dev Loop v3 policy on main at
`d358e3f4f7d7335fb3bbbff93a05a86f60aefdc1`. Build 90 product-source reconciliation
is a separate change, not evidence that the older PR already merged.

**Every distributed build records both its exact Git SHA and source branch/worktree.**
A build number alone never identifies a tree.
