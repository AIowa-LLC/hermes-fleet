# Privacy manifest and required-reason API audit

Issue #13 records the privacy posture of the shipping `HermesFleetApp` target.
The audited app target owns the manifest at
`HermesFleetApp/PrivacyInfo.xcprivacy`; `project.yml` adds that file to the
target resources and XcodeGen produces the corresponding resource phase.

Audit snapshot: source `788907a5ed591ad8b59319fddddf0d6d58dd57d4`
(2026-09-29), checked with `bash scripts/privacy_required_reason_audit.sh`.
This is source-only evidence. Re-run against the exact RC and inspect the
built/archive copy and resolved dependencies before App Store Connect use.

## Scope and dependency graph

The shipping target links the local `FleetCore`, `FleetNetworking`,
`FleetSecurity`, `FleetPersistence`, and `FleetUI` packages. `FleetUI` links
the pinned SwiftStreamingMarkdown revision
`5f7c04e0558df6146f90d482edb62cb456986bda`, and (since #109) declares
HighlightSwift directly at the same revision (`99c431b`) that
SwiftStreamingMarkdown already pins transitively, so the resolved graph is
unchanged.

The Terminal adds SwiftTerm (MIT, `FleetUI`, pinned to the v1.18.0 commit
`7691f85b222a67a66b58499e1b2647443cf0dda7`) and swift-nio-ssh (Apache 2.0,
`FleetNetworking`, v0.15.5 commit `e5c5ca7f3a57d8a5361e8c773c9ef98d8db3ca7e`)
with its swift-nio (exactly 2.106.1), swift-crypto and swift-atomics
dependencies. SwiftTerm also brings swift-argument-parser and
swift-docc-plugin into the resolved graph for its own tools; neither is
linked into the app. The final-RC archive audit below must cover these.

The repository does not commit `Package.resolved` or SwiftPM's checkout
directory (`Package.resolved` is ignored), so a fresh clone cannot prove the
resolved transitive dependency graph or inspect third-party bundle manifests.
SwiftPM resolves that graph during the build. A final RC audit must inspect
the resolved graph and every embedded framework/library or package bundle in
the archive. The app manifest cannot substitute for a third-party SDK
manifest when Apple requires the SDK to carry its own declarations.

The source audit covers production Swift in `HermesFleetApp/` and every local
package `Sources/` directory. Tests, documentation, comments, and derived
build products are excluded from call-site findings.

## Findings and declarations

| Required-reason category | Finding | Declaration |
| --- | --- | --- |
| UserDefaults | Used for app-owned settings, navigation state, profile selection, and other app-private preferences. No app-group or system-domain access. | `NSPrivacyAccessedAPICategoryUserDefaults` / `CA92.1` |
| File timestamp | No production call sites. | None |
| System boot time | No production call sites. | None |
| Disk space | No production call sites. | None |
| Active keyboards | No production call sites. | None |

### UserDefaults source locations

The scanner reports 53 production API hits in app-owned defaults used for
local settings/state. Line numbers belong to the source snapshot above.

| File | Lines |
| --- | --- |
| `HermesFleetApp/FleetConversationShortcuts.swift` | 45 |
| `HermesFleetApp/FleetServiceGraph.swift` | 80, 261 |
| `Packages/FleetCore/Sources/FleetCore/ConversationPinning.swift` | 77, 79, 92, 111 |
| `Packages/FleetPersistence/Sources/FleetPersistence/FileConversationPinStore.swift` | 35, 38 |
| `Packages/FleetSecurity/Sources/FleetSecurity/KeychainInstallHygiene.swift` | 65, 70, 162 |
| `Packages/FleetUI/Sources/FleetUI/AppEnvironment.swift` | 633 |
| `Packages/FleetUI/Sources/FleetUI/AppLockController.swift` | 145, 160 |
| `Packages/FleetUI/Sources/FleetUI/ConnectionIntentStore.swift` | 12, 15 |
| `Packages/FleetUI/Sources/FleetUI/ConversationToolingViewModel.swift` | 69, 111, 113 |
| `Packages/FleetUI/Sources/FleetUI/CronHomeView.swift` | 197, 460 |
| `Packages/FleetUI/Sources/FleetUI/FleetAccent.swift` | 108, 110 |
| `Packages/FleetUI/Sources/FleetUI/FleetAppearance.swift` | 45, 47 |
| `Packages/FleetUI/Sources/FleetUI/FleetDestinations.swift` | 92, 98, 108 |
| `Packages/FleetUI/Sources/FleetUI/FleetTabView.swift` | 145, 172 |
| `Packages/FleetUI/Sources/FleetUI/FleetTerminalModel.swift` | 32, 34 |
| `Packages/FleetUI/Sources/FleetUI/FleetThemePalette.swift` | 662, 665, 693 |
| `Packages/FleetUI/Sources/FleetUI/FleetUnreadStore.swift` | 17, 25, 34, 43, 61, 72, 80, 88 |
| `Packages/FleetUI/Sources/FleetUI/GatewayResourceView.swift` | 64, 71, 207 |
| `Packages/FleetUI/Sources/FleetUI/KanbanBoardSelectionStore.swift` | 17, 20, 42 |
| `Packages/FleetUI/Sources/FleetUI/ReasoningPresentation.swift` | 20 |
| `Packages/FleetUI/Sources/FleetUI/RoomChatView.swift` | 646, 702, 745, 763 |

The source also reads local file-size and file-attribute values for attachment
handling, but the current Apple required-reason table audited by the scanner
does not list those calls as a required-reason category. Recheck any new API
use against Apple's current table rather than expanding the manifest by guess.

Fleet does not declare collected data or tracking in this manifest:
`NSPrivacyCollectedDataTypes` is empty and `NSPrivacyTracking` is false.
Network access to a gateway configured by the user is Fleet functionality, not
tracking or a reason to add a fabricated collection declaration here.

The declaration follows Apple's required-reason guidance: `CA92.1` is limited
to information accessible only to this app. Build 104 turns on the App Group
`group.com.aiowa.hermesfleet` (#244) for a shared file container read by the
widget and the Notification Service Extension. The app does not read or write an
App Group `UserDefaults` suite, so `CA92.1` still covers its defaults use; if a
shared suite is added, add reason `1C8F.1`. Re-run the release preflight privacy
validation for build 104, which is the first build with the group on. A future
use of file metadata, boot time, disk-space, or active-keyboard APIs must update
both the source manifest and the audit rationale with the exact approved reason.

The source scanner's API table is pinned to Apple's current
[`NSPrivacyAccessedAPIType` documentation](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype).
Apple also states that required-reason APIs used by third-party SDKs must be
declared in the SDK's own privacy manifest:
[`Describing use of required reason API`](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api),
[`Privacy manifest files`](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files), and
[`TN3183`](https://developer.apple.com/documentation/technotes/tn3183-adding-required-reason-api-entries-to-your-privacy-manifest).
The current File Timestamp list includes `creationDate`, `modificationDate`,
`fileModificationDate`, `contentModificationDateKey`, `creationDateKey`,
`getattrlist`, `getattrlistbulk`, `fgetattrlist`, `stat`, and `fstat`. The
current Disk Space list includes the four capacity keys, `systemFreeSize`,
`systemSize`, `statfs`, `statvfs`, `fstatfs`, `fstatvfs`, `getattrlist`,
`fgetattrlist`, and `getattrlistat`. `lstat` and `fstatat` were specifically
reviewed but are not listed in Apple's current table, so the audit does not
pretend they are covered required-reason APIs. Shared APIs are mapped to every
Apple category that lists them.

Third-party SDK manifests remain the SDK owners' responsibility; the app
manifest does not substitute for a manifest inside an SDK bundle.

## Performance diagnostics review (F0)

The `OSSignposter` intervals (`FleetSignposts`) and the `MXMetricManager`
subscriber (`FleetMetricKitSubscriber`) introduce no new data-collection
category and no new required-reason API:

- Signposts are local `os` trace points that carry no caller strings (closed
  enum names, fixed literal end markers, one `privacy: .private` count).
- MetricKit payloads are delivered by iOS to the app and reduced on the device
  to numbers only. The subscriber makes no network call, and the summary (one
  small JSON file under `Caches/FleetPerformance` plus memory) is never
  uploaded. It leaves the device only inside the user-initiated, redacted
  "Report a Problem" Copy/Share.
- The summary file is written with `Data.write` and removed with
  `FileManager.removeItem`; neither reads file timestamps or disk space, so
  the audited category set is unchanged and `PrivacyInfo.xcprivacy` stays as is.

## Deterministic checks

Run from the repository root:

```bash
bash scripts/privacy_manifest_validate.sh
bash scripts/privacy_required_reason_audit.sh
bash scripts/privacy_required_reason_audit_test.sh
bash scripts/xcodegen_drift_gate.sh
```

The validator checks the source file's type, exact root keys, malformed or
duplicate entries, approved reason values, absence of collection/tracking, and
the exact audited category set. When an archive or built app exists, prove the
shipping copy rather than trusting the source file alone:

```bash
bash scripts/privacy_manifest_validate.sh \
  --built-app build/release-preflight/HermesFleetApp.xcarchive/Products/Applications/HermesFleetApp.app
```

The release preflight in Issue #14 reuses this same validator for archive
proof. It must fail if the manifest disappears or changes shape in the
shipping bundle.

## Final-RC dependency handoff

For the exact release candidate, record the resolved SwiftPM graph and
inspect the archive for every embedded framework, dynamic library, and package
bundle. For each item, record whether it contains `PrivacyInfo.xcprivacy`,
whether it uses a required-reason API, and whether Apple lists it among SDKs
that require a manifest/signature. The final archive—not this source-only
audit—is the evidence for the shipping binary.
