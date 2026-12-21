import Foundation
import FleetCore
import FleetNetworking
import FleetSecurity
import FleetPersistence
import FleetUI
import FleetClientKit

/// Builds the concrete service graph for the app composition root.
///
/// This is the ONLY place in the app target that imports FleetNetworking and
/// wires the concrete transport/registry/roster services into the observable
/// `AppEnvironment` (behind FleetCore seams). SwiftUI never imports the
/// transport module (M0 hard guard, enforced by ModuleBoundaryTests).
///
/// Debug simulator builds use the scripted fleet so navigation can be tested
/// without a live Hermes gateway. Physical-device Debug and Release builds
/// wire real Keychain + SwiftData + live transports.
@MainActor
enum FleetServiceGraph {
    /// One process-wide owner for ephemeral username/password sessions. The
    /// cookie never leaves this actor and is never persisted.
    nonisolated static let sharedSessionStore = GatewaySessionStore()

    /// The process-wide runtime. The iPhone window and the CarPlay scene
    /// share it; CarPlay can launch the app with no iPhone window at all.
    static let sharedEnvironment: AppEnvironment = makeDefaultEnvironment()

    /// The process-wide App Lock controller, shared the same way.
    static let sharedLockController: AppLockController = makeLockController()

    static func makeDefaultEnvironment() -> AppEnvironment {
        // FOS-4 UI-test hygiene: `HERMES_FLEET_CONTINUE_RESET=1` deletes the
        // persisted recent-open index so Continue's empty state is
        // deterministically reachable in a shared simulator container (other
        // suites' conversation/room opens persist in the same file).
        if ProcessInfo.processInfo.environment["HERMES_FLEET_CONTINUE_RESET"] == "1" {
            try? FileManager.default.removeItem(at: FleetContinueIndexStore.defaultURL())
        }
        // DEV14 UI-test seed (simulator only): two recent conversations with
        // the SAME bot on the SAME gateway, so a UI test can prove Home tells
        // them apart by their own titles. Synthetic, deterministic ids that
        // match the scripted session list.
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["HERMES_FLEET_CONTINUE_SEED"] == "same-bot" {
            try? FileManager.default.removeItem(at: FleetContinueIndexStore.defaultURL())
            let route = Route(gatewayID: GatewayID(rawValue: "workstation"), profileSlug: ProfileSlug(rawValue: "default"))
            let seeds = [("workstation.default.s2", "Replay plan review", -600.0),
                         ("workstation.default.s1", "Fleet setup", -300.0)]
            for (sessionID, title, offset) in seeds {
                let clocked = FleetContinueIndexStore(url: FleetContinueIndexStore.defaultURL(), now: { Date().addingTimeInterval(offset) })
                clocked.recordConversationOpen(
                    route: route, sessionID: sessionID, canonical: false,
                    title: title, subtitle: "Default · Workstation",
                    sessionTitle: title, botName: "Default", gatewayName: "Workstation")
            }
        }
        #endif
        // P0-5: the scripted fleet is for the SIMULATOR ONLY — a Debug build
        // running on a physical device is Tony's live-dogfood lane and must
        // get the REAL production graph (real Keychain + live transports).
        // The old `#if DEBUG` alone silently shipped the fake fleet to the
        // device: scripted connect was a no-op (no socket EVER opened) and a
        // user-added gateway reported a healthy-but-empty roster — the app
        // looked "Auth configured" yet never talked to the gateway.
        #if DEBUG && targetEnvironment(simulator)
        let environment = makeSimulatorEnvironment()
        #else
        let environment = makeProductionEnvironment()
        #endif
        // The app's own URL scheme lets the pairing flow recognise `<scheme>://pair#…` links
        // (the /pair web page opens the app with one). Conversation links share the scheme.
        environment.pairing.appURLScheme = FleetAppIdentity.conversationURLScheme
        return environment
    }

    /// Builds the H1 app-lock controller.
    ///
    /// Provider + mode selection:
    /// - Release: real `LocalAuthenticationBiometricAuth` with
    ///   `.followSetting` mode → the persisted toggle (default ON) gates the
    ///   UI; biometrics with automatic device-passcode fallback. Launch
    ///   environment can NOT change this: every lock override is compiled out
    ///   of Release (`#if DEBUG`), so a Release process cannot be launched
    ///   with App Lock disabled.
    /// - DEBUG: scripted auth driven by `HERMES_FLEET_APP_LOCK` /
    ///   `HERMES_FLEET_LOCK_AUTH` launch env so the deterministic UI suites
    ///   stay green and the H1 UI tests can force lock states deterministically.
    ///
    /// DEBUG-only launch-env overrides:
    ///   `HERMES_FLEET_APP_LOCK` = `disabled`|`off` → never lock,
    ///                             `enabled`|`on` → always lock,
    ///                             `follow` → respect the persisted toggle
    ///                             (unset behaves as disabled in DEBUG).
    ///   `HERMES_FLEET_LOCK_AUTH` = `success` (default), `fail`, `fail-all`.
    ///   `HERMES_FLEET_LOCK_RESET` = `1` clears the persisted toggle.
    /// `scripts/security_hygiene_guard.py` fails CI if any of these is read
    /// outside a DEBUG block.
    @MainActor
    static func makeLockController() -> AppLockController {
        let env = ProcessInfo.processInfo.environment

        let mode = lockMode(environment: env, overridesEnabled: lockOverridesEnabled)

        #if DEBUG
        // H1 test hygiene: `HERMES_FLEET_LOCK_RESET=1` clears the persisted
        // toggle so the default-ON / persistence UI tests are deterministic
        // regardless of earlier runs sharing the same simulator app container.
        if env["HERMES_FLEET_LOCK_RESET"] == "1" {
            let key = AppLockController.defaultsKey
            UserDefaults.standard.removeObject(forKey: key)
        }
        #endif

        #if DEBUG
        let auth: any AppLockBiometricAuth = makeScriptedLockAuth(env)
        #else
        let auth: any AppLockBiometricAuth = LocalAuthenticationBiometricAuth()
        #endif

        return AppLockController(auth: auth, mode: mode)
    }

    /// True only in DEBUG builds. Release always reports false, which makes
    /// `lockMode` ignore the environment entirely.
    nonisolated static var lockOverridesEnabled: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// Pure lock-mode selection. `overridesEnabled == false` (always the case
    /// in Release) yields `.followSetting` regardless of `environment`; the
    /// `HERMES_FLEET_APP_LOCK` read itself only exists in DEBUG builds.
    nonisolated static func lockMode(
        environment: [String: String],
        overridesEnabled: Bool
    ) -> AppLockController.Mode {
        #if DEBUG
        if overridesEnabled {
            switch environment["HERMES_FLEET_APP_LOCK"] {
            case "disabled", "off", "":
                return .disabled
            case "enabled", "on":
                return .enabled
            case "follow":
                return .followSetting
            default:
                // No env in DEBUG: keep the existing deterministic UI suites
                // green (they cold-launch straight into the roster). H1 UI
                // tests opt in via launch env.
                return .disabled
            }
        }
        #endif
        return .followSetting
    }

    #if DEBUG
    /// Scripted lock auth for deterministic H1 UI tests (DEBUG only).
    private static func makeScriptedLockAuth(
        _ env: [String: String]
    ) -> any AppLockBiometricAuth {
        switch env["HERMES_FLEET_LOCK_AUTH"] {
        case "fail":
            return ScriptedLockAuth(biometricResult: .failure, passcodeSucceeds: true)
        case "fail-all":
            return ScriptedLockAuth(biometricResult: .failure, passcodeSucceeds: false)
        default:
            return ScriptedLockAuth(biometricResult: .success, passcodeSucceeds: true)
        }
    }

    /// F3 UI-test knob (DEBUG simulator only): `HERMES_FLEET_ZERO_GATEWAYS=1`
    /// suppresses the scripted seed registrations so the app launches with an
    /// EMPTY registry — the brand-new-user empty state with the F3 onboarding
    /// CTA is then reachable in a deterministic UI test.
    nonisolated static var zeroGatewaysEnabled: Bool {
        ProcessInfo.processInfo.environment["HERMES_FLEET_ZERO_GATEWAYS"] == "1"
    }

    /// F4 UI-test knob (DEBUG simulator only): `HERMES_FLEET_SINGLE_GATEWAY=1`
    /// seeds exactly ONE scripted gateway so the remove-the-final-gateway →
    /// first-run-setup transition is deterministically walkable.
    nonisolated static var singleGatewayEnabled: Bool {
        ProcessInfo.processInfo.environment["HERMES_FLEET_SINGLE_GATEWAY"] == "1"
    }

    /// True Bots Mode UI-test knob (DEBUG simulator only):
    /// `HERMES_FLEET_BOT_CHAT_FAIL=1` makes the scripted canonical-chat
    /// lookup throw, so the fail-closed tap behavior (retryable error, no
    /// fork, no navigation) is deterministically walkable.
    nonisolated static var botChatLookupFails: Bool {
        ProcessInfo.processInfo.environment["HERMES_FLEET_BOT_CHAT_FAIL"] == "1"
    }

    /// Bots-presence sync UI-test knob: the workstation roster starts down
    /// and recovers only after the lifecycle connect path succeeds.
    nonisolated static var connectSyncEnabled: Bool {
        ProcessInfo.processInfo.environment["HERMES_FLEET_CONNECT_SYNC"] == "1"
    }
    #endif

    // MARK: Production — real stores + live transports

    static func makeProductionEnvironment() -> AppEnvironment {
        // P0.3d: reconcile the Keychain with this install BEFORE any store is
        // built or the registry hydrates, so a reinstall never inherits the
        // deleted install's credentials, tokens, pins or approvals.
        let keychain = runFirstLaunchKeychainHygiene()

        // The U2 UI writes credentials here (saveCredential → KeychainCredentialStore)
        // and every authenticator reads from THIS SAME store, so a credential
        // entered in the UI reaches the live gateway (L1 fix: store split).
        let credentialStore = KeychainCredentialStore(keychain: keychain)
        // T3: per-gateway TLS pin store (TOFU SPKI pinning). Shared by every
        // transport the graph builds so all four connection surfaces (probe,
        // roster, lifecycle, conversation) enforce the SAME pin per gateway.
        let pinStore = KeychainPinStore(keychain: keychain)
        let ownerEnrollment = OwnerEnrollmentClient(
            credentialStore: credentialStore,
            identityStore: KeychainOwnerEnrollmentIdentityStore(keychain: keychain),
            pinStore: pinStore,
            approvalStore: pinStore)

        // P0-4: the SAME file-backed SwiftData cache that holds transcripts +
        // health stats also backs the durable gateway-record store — a
        // user-added gateway is persisted on Add and restored on launch.
        let (cacheStore, persistentCache, cacheRecovery) = makeFileBackedCache()

        let registry: any GatewayRegistryManaging = GatewayRegistryService(
            credentials: credentialStore,
            connectionFactory: makeProbeFactory(credentialStore: credentialStore, pinStore: pinStore),
            recordStore: cacheStore,
            pinStore: pinStore,
            enrollmentCleanup: ownerEnrollment
        )
        let roster: any FleetRosterProviding = FleetRosterService(
            registry: registry,
            credentials: credentialStore,
            sessionFactory: makeSessionFactory(credentialStore: credentialStore, pinStore: pinStore)
        )
        let sessionList: any SessionListProviding = GatewaySessionListService(
            registry: registry,
            credentials: credentialStore,
            sessionFactory: makeSessionFactory(credentialStore: credentialStore, pinStore: pinStore)
        )
        // The file-backed SwiftData cache doubles as the health-stats store
        // (H2): same non-secret persistence seam, one store file.
        let cache: any CacheStoring = cacheStore
        // ADR-0012: the launch cache rides the SAME container (non-secret
        // posture + file protection) with its own row models.
        let launchCache = makeLaunchCache(for: persistentCache)
        let health = GatewayHealthStatsAccumulator(store: cacheStore)
        let localNotifier = makeLocalNotifier()

        let environment = AppEnvironment(
            registry: registry,
            roster: roster,
            cache: cache,
            tlsPinStore: pinStore,
            tlsApprovalStore: pinStore,
            tlsKeyProbe: TLSPresentedKeyProbe(),
            sessionList: sessionList,
            connectionFactory: makeConnectionFactory(
                credentialStore: credentialStore, health: health, pinStore: pinStore),
            conversationFactory: makeConversationFactory(credentialStore: credentialStore, pinStore: pinStore),
            kanbanWatcherFactory: makeKanbanWatcherFactory(credentialStore: credentialStore, pinStore: pinStore),
            managementSeamFactory: makeManagementSeamFactory(credentialStore: credentialStore, pinStore: pinStore),
            cronDashboardFactory: makeCronDashboardFactory(credentialStore: credentialStore, pinStore: pinStore),
            sessionSearchFactory: makeSessionSearchFactory(credentialStore: credentialStore, pinStore: pinStore),
            artifactRetrievalFactory: makeArtifactRetrievalFactory(credentialStore: credentialStore, pinStore: pinStore),
            learningSeamFactory: makeLearningSeamFactory(credentialStore: credentialStore, pinStore: pinStore),
            learningSnapshotStore: persistentCache,
            projectsSeamFactory: makeProjectsSeamFactory(credentialStore: credentialStore, pinStore: pinStore),
            projectsSnapshotStore: persistentCache,
            botModeChatFactory: makeBotModeChatFactory(credentialStore: credentialStore, pinStore: pinStore),
            botProfileFactory: makeBotProfileFactory(credentialStore: credentialStore, pinStore: pinStore),
            roomSourceFactory: makeRoomSourceFactory(credentialStore: credentialStore, pinStore: pinStore),
            roomCommandFactory: makeRoomCommandFactory(credentialStore: credentialStore, pinStore: pinStore),
            roomDriverStatusFactory: makeRoomDriverStatusFactory(credentialStore: credentialStore, pinStore: pinStore),
            roomLinkFactory: makeRoomLinkFactory(credentialStore: credentialStore, pinStore: pinStore),
            health: health,
            // R9-T1: the approval banner's FaceID gate rides the SAME
            // LocalAuthentication seam as the app lock (release: real
            // LAContext; DEBUG device dogfood too, since makeDefaultEnvironment
            // only scripts the SIMULATOR).
            biometrics: makeApprovalBiometrics(),
            liveOpsFactory: makeLiveOpsFactory(credentialStore: credentialStore, pinStore: pinStore),
            inboxHistory: FileInboxHistoryStore(),
            // B3: local approval notifications (system in release; scripted
            // in the DEBUG simulator so tests never see a permission prompt).
            localNotifier: localNotifier,
            inboxURLScheme: FleetAppIdentity.current.conversationURLScheme,
            seedRegistrations: [],
            // R10-T4: the REAL on-device voice engine (Speech framework STT +
            // AVSpeechSynthesizer TTS) — a documented client-side deviation:
            // the gateway has no client-audio upload (server.py:17334 listens
            // on the gateway's own mic), so iOS transcribes locally and
            // submits text. See docs/R10-pocket-parity-ii.md.
            voiceEngineFactory: { SpeechVoiceIO() },
            // Voice notes: a recording the user chooses to attach, staged
            // through `file.attach` with an on-device transcript for the
            // composer. Audio leaves the phone only when they send one.
            voiceNoteRecorderFactory: { AudioVoiceNoteRecorder() },
            // Connection intent is deliberately non-secret, but must survive
            // process relaunch so lifecycle restoration is real in production.
            connectionIntentDefaults: UserDefaults.standard,
            gatewaySessionInvalidator: { id in
                await FleetServiceGraph.sharedSessionStore.invalidate(gatewayID: id)
            },
            gatewaySessionInvalidatorAll: {
                await FleetServiceGraph.sharedSessionStore.invalidateAll()
            },
            // ADR-0012: SwiftData-backed launch cache (same container as
            // the cache store — non-secret posture, shared file protection).
            launchCache: launchCache,
            localCacheRecovery: cacheRecovery,
            ownerEnrollment: ownerEnrollment,
            pairingService: GatewayPairingClient(),
            nativeOAuthSignIn: { gateway in
                guard let client = makeNativeOAuthClient(
                    gateway: gateway,
                    pinStore: pinStore,
                    browser: NativeOAuthWebAuthenticationPresenter()) else {
                    throw NativeOAuthError.internalError("Gateway endpoint is not configured")
                }
                _ = try await client.authenticate()
            },
            nativeOAuthSignOut: { gatewayID in
                try await KeychainOAuthTokenStore().deleteTokenPair(for: gatewayID)
            },
            // Terminal: SSH with this iPhone's own key. The key and the
            // remembered server fingerprints live in the Keychain (this
            // device only); host, port and user name are app preferences.
            terminal: FleetTerminalServices(
                connector: NIOSSHTerminalConnector(),
                identity: KeychainTerminalIdentityStore(),
                knownHosts: KeychainTerminalKnownHostStore(),
                hostSettings: TerminalHostSettingsStore()
            )
        )
        environment.pushNotifications = makePushNotifications(
            credentialStore: credentialStore, pinStore: pinStore, notifier: localNotifier,
            showsDetails: { [weak environment] in
                guard let inbox = environment?.inboxNotifications else { return false }
                return inbox.settings.showsRequestDetails && !inbox.isAppLockEnabled
            })
        return environment
    }

    /// Push notifications through a relay (off until the user turns them on).
    /// The relay URL comes from the build (`FleetPushRelayURL`, empty by
    /// default) or from Settings. Gateway registrations use the same
    /// dashboard credentials and pinned session as Live Ops.
    static func makePushNotifications(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring,
        notifier: any FleetLocalNotifier,
        showsDetails: @escaping @MainActor () -> Bool,
        bundle: Bundle = .main
    ) -> PushNotificationsController {
        let shared = FleetSharedServices.live(bundle: bundle)
        let relayText = (bundle.object(forInfoDictionaryKey: "FleetPushRelayURL") as? String) ?? ""
        let registrar = PushRegistrar(
            relay: PushRelayClient(),
            store: KeychainPushRegistrationStore(),
            makeKeyID: { RelayKeyID.generate() })
        return PushNotificationsController(
            defaultRelayURL: PushRelayURL.parse(relayText),
            registrar: registrar,
            pushKey: FleetPushKey(keychain: shared.pushKeychain),
            gatewayFactory: makePushGatewayFactory(credentialStore: credentialStore, pinStore: pinStore),
            notifier: notifier,
            bundleID: bundle.bundleIdentifier ?? "",
            environment: PushAPNsEnvironment.current(bundle: bundle),
            deviceLabel: "Hermes Fleet on iPhone",
            showsDetails: showsDetails,
            publishDetails: { allowed in
                try? PushDetailsMarker(container: shared.container).setAllowed(allowed)
            })
    }

    nonisolated private static func makePushGatewayFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetPushGatewayFactory {
        { gateway in
            guard let base = gateway.endpoint else { return nil }
            let httpSession = makeGatewayHTTPSession(gateway: gateway, pinStore: pinStore)
            return DashboardPushRegistrationClient(
                baseURL: base,
                httpCredential: makeDashboardHTTPCredential(
                    gateway: gateway, credentialStore: credentialStore, pinStore: pinStore,
                    urlSession: httpSession),
                urlSession: httpSession)
        }
    }

    /// Sandbox location of the file-backed cache. Shared by
    /// `makeFileBackedCache` and the first-launch evidence check so they can
    /// never disagree about where "this app has launched before" is recorded.
    private static func cacheDirectoryURL() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent(FleetAppIdentity.cacheDirectoryName, isDirectory: true)
    }

    /// True when an earlier launch of this app already created its cache
    /// directory in the sandbox. `makeFileBackedCache` creates it eagerly on
    /// every production launch, so every build that ever ran the production
    /// graph (including the shipped build that predates the Keychain purge)
    /// leaves it behind, while a fresh install or reinstall starts without it
    /// (the sandbox is deleted with the app; the Keychain is not). MUST be
    /// evaluated before `makeFileBackedCache` runs in this launch.
    static func hasPriorInstallEvidence(cacheDirectory: URL? = nil) -> Bool {
        FileManager.default.fileExists(atPath: (cacheDirectory ?? cacheDirectoryURL()).path)
    }

    /// P0.3d first-launch Keychain purge; see `KeychainInstallHygiene` for
    /// the fresh-install vs upgrade decision. DEBUG-only escape hatch:
    /// `HERMES_FLEET_SKIP_KEYCHAIN_PURGE=1` lets device UI suites that seed
    /// the Keychain ahead of the first launch keep their fixtures.
    static func runFirstLaunchKeychainHygiene() -> any KeychainSession {
        #if DEBUG
        if ProcessInfo.processInfo.environment["HERMES_FLEET_SKIP_KEYCHAIN_PURGE"] == "1" {
            return LiveKeychainSession()
        }
        #endif
        let session = InstallReconciledKeychainSession(hasPriorInstallEvidence: hasPriorInstallEvidence())
        session.reconcile()
        moveKeychainItemsOutOfSharedGroup(keychain: session)
        return session
    }

    /// Moves gateway credentials, tokens, pins and the other app-private
    /// Keychain items that an earlier build saved in the shared keychain
    /// group (where the notification extension can read them) into the app's
    /// own group. See `KeychainPrivateGroupMigration`.
    static func moveKeychainItemsOutOfSharedGroup(
        keychain: any KeychainSession,
        configuration: FleetSharedConfiguration = FleetSharedConfiguration(bundle: .main),
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) {
        let shared = configuration.keychainAccessGroup
        KeychainPrivateGroupMigration(keychain: keychain).runIfNeeded(
            sharedGroup: shared,
            privateGroup: appPrivateKeychainGroup(sharedGroup: shared, bundleIdentifier: bundleIdentifier)
        )
    }

    /// The app's own keychain group: the team prefix of the resolved shared
    /// group plus the app's bundle identifier, matching the first entry of
    /// `keychain-access-groups` in Config/SharedGroups.entitlements. Nil when
    /// either part is missing.
    static func appPrivateKeychainGroup(sharedGroup: String?, bundleIdentifier: String?) -> String? {
        let suffix = "." + FleetSharedConfiguration.keychainAccessGroupSuffix
        guard let sharedGroup, sharedGroup.hasSuffix(suffix), sharedGroup.count > suffix.count,
              let bundleIdentifier, !bundleIdentifier.isEmpty else { return nil }
        return String(sharedGroup.dropLast(suffix.count)) + "." + bundleIdentifier
    }

    /// Approval-gate biometrics. The gate must be REAL on any device build
    /// (Debug dogfood included) — a scripted-success provider would let
    /// Approve silently pass with no FaceID prompt. Scripted auth is for the
    /// DEBUG SIMULATOR only (deterministic UI tests via
    /// `HERMES_FLEET_APPROVAL_BIOMETRIC`: `success` default, `fail`,
    /// `unavailable`).
    /// B3: the local notifier. Release posts through UNUserNotificationCenter;
    /// the DEBUG simulator records posts in process instead.
    static func makeLocalNotifier() -> any FleetLocalNotifier {
        #if DEBUG && targetEnvironment(simulator)
        return ScriptedLocalNotifier()
        #else
        return SystemLocalNotifier()
        #endif
    }

    static func makeApprovalBiometrics() -> any AppLockBiometricAuth {
        #if DEBUG && targetEnvironment(simulator)
        switch ProcessInfo.processInfo.environment["HERMES_FLEET_APPROVAL_BIOMETRIC"] {
        case "fail":
            return ScriptedLockAuth(biometricResult: .failure, passcodeSucceeds: false)
        case "unavailable":
            return ScriptedLockAuth(biometricResult: .unavailable, passcodeSucceeds: false)
        default:
            return ScriptedLockAuth(biometricResult: .success, passcodeSucceeds: true)
        }
        #else
        // Device (Debug dogfood + Release) and production: real LAContext.
        return LocalAuthenticationBiometricAuth()
        #endif
    }

    /// t_3b321b7b: real per-gateway kanban board watcher — the
    /// `KanbanEventStreamClient` over the dashboard's kanban plugin surface,
    /// authenticating through the SAME per-gateway authenticator seam (WS
    /// ticket/loopback token) plus the strategy-appropriate HTTP credential
    /// for the board fetch. `nonisolated` for the same reason as the other
    /// factory closures.
    nonisolated private static func makeKanbanWatcherFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetKanbanWatcherFactory {
        { gateway in
            // F2: no compiled loopback default. A gateway row with no
            // endpoint gets an honest not-configured stub — the UI surfaces
            // "add a gateway" instead of silently probing a phantom
            // localhost.
            guard let base = gateway.endpoint else {
                return UnconfiguredKanbanWatcher()
            }
            let urlSession = makeGatewayHTTPSession(gateway: gateway, pinStore: pinStore)
            let authenticator = makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore)
            let httpCredential = makeDashboardHTTPCredential(
                gateway: gateway, credentialStore: credentialStore, pinStore: pinStore, urlSession: urlSession)
            return KanbanEventStreamClient(
                gatewayID: gateway.id,
                baseURL: base,
                authenticator: authenticator,
                httpCredential: httpCredential,
                urlSession: urlSession,
                sessionFactory: makeSessionFactory(gateway: gateway, pinStore: pinStore)
            )
        }
    }

    /// The dashboard HTTP credential resolution shared by the kanban board
    /// fetches and the Card B cron REST client (one seam per gateway, no
    /// second credential path):
    /// - loopback/session/bearer → the stored token as
    ///   `X-Hermes-Session-Token`;
    /// - username/password → a fresh `POST /auth/password-login` cookie per
    ///   resolution (the ticket-mint freshness discipline).
    nonisolated private static func makeDashboardHTTPCredential(
        gateway: FleetGateway,
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring,
        urlSession: URLSession
    ) -> @Sendable () async throws -> KanbanEventStreamClient.HTTPCredential {
        let strategy = gateway.authConfiguration.strategy
        let base = gateway.endpoint
        return {
            switch strategy {
            case .none:
                return .none
            case .loopbackToken, .sessionToken, .bearerToken:
                // The stored token authenticates HTTP dashboard routes via
                // the X-Hermes-Session-Token header (loopback/legacy token
                // path; session/bearer deployments that gate HTTP behind
                // OAuth cookies surface as a 401 → the view's error state,
                // honestly).
                if let credential = try? await credentialStore.loadCredential(for: gateway.id) {
                    return .sessionTokenHeader(credential.rawValue)
                }
                return .none
            case .deviceCredential:
                guard let base,
                      let credential = try? await credentialStore.loadCredential(for: gateway.id) else {
                    throw KanbanBoardError.malformedResponse("no credential stored")
                }
                let handler = PinningTrustHandler(
                    gatewayID: gateway.id, pinStore: pinStore,
                    approvalStore: pinStore.firstUseApprovalsOrDenyAll())
                let cookie = try await FleetServiceGraph.sharedSessionStore.lease(gatewayID: gateway.id) {
                    try await DeviceLoginClient(
                        baseURL: base, deviceCredential: credential.rawValue, trustHandler: handler).login()
                }
                return .cookie(cookie)
            case .usernamePassword:
                guard let base,
                      let credential = try? await credentialStore.loadCredential(for: gateway.id),
                      let username = credential.username else {
                    throw KanbanBoardError.malformedResponse("no credential stored")
                }
                let cookie = try await PasswordLoginClient(baseURL: base, urlSession: urlSession).login(
                    username: username, password: credential.rawValue)
                return .cookie(cookie)
            case .oauthNative:
                guard let client = makeNativeOAuthClient(
                    gateway: gateway,
                    pinStore: pinStore,
                    browser: UnavailableNativeOAuthBrowser(),
                    urlSession: urlSession) else {
                    throw KanbanBoardError.malformedResponse("gateway endpoint is not configured")
                }
                let token = try await client.validAccessToken()
                return .bearer(token)
            }
        }
    }

    /// Card B: real per-gateway dashboard cron seam — the `DashboardCronClient`
    /// over the REST `/api/cron/jobs*` surface, using the SAME HTTP credential
    /// resolution as the kanban REST fetches.
    nonisolated private static func makeCronDashboardFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetCronDashboardFactory {
        { gateway in
            // F2: no compiled loopback default — see makeKanbanWatcherFactory.
            guard let base = gateway.endpoint else {
                return UnsupportedCronDashboard()
            }
            let urlSession = makeGatewayHTTPSession(gateway: gateway, pinStore: pinStore)
            return DashboardCronClient(
                gatewayID: gateway.id,
                baseURL: base,
                httpCredential: makeDashboardHTTPCredential(
                    gateway: gateway, credentialStore: credentialStore, pinStore: pinStore, urlSession: urlSession),
                urlSession: urlSession
            )
        }
    }

    /// Conversation search on each gateway (`GET /api/sessions/search`), with
    /// the same pinned session and credential resolution as the cron
    /// client. A gateway with no REST endpoint can't be searched.
    nonisolated private static func makeSessionSearchFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetSessionSearchFactory {
        { gateway in
            guard let base = gateway.endpoint else { return nil }
            let urlSession = makeGatewayHTTPSession(gateway: gateway, pinStore: pinStore)
            return DashboardSessionSearchClient(
                gatewayID: gateway.id,
                baseURL: base,
                httpCredential: makeDashboardHTTPCredential(
                    gateway: gateway, credentialStore: credentialStore, pinStore: pinStore, urlSession: urlSession),
                urlSession: urlSession
            )
        }
    }

    /// Card D: real per-gateway artifact retriever — the authenticated
    /// `GET /api/media` client (card C), using the SAME credential resolution
    /// as the kanban/cron REST fetches. Inline generation media and the
    /// Artifacts destination both go through this one seam.
    nonisolated private static func makeArtifactRetrievalFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetArtifactRetrievalFactory {
        { gateway in
            // F2: no compiled loopback default — see makeKanbanWatcherFactory.
            GatewayArtifactRetrieval.make(
                gateway: gateway,
                credentialStore: credentialStore,
                pinStore: pinStore,
                sessionStore: FleetServiceGraph.sharedSessionStore,
                nativeOAuthClient: makeNativeOAuthClient(
                    gateway: gateway,
                    pinStore: pinStore,
                    browser: UnavailableNativeOAuthBrowser()))
        }
    }

    /// Real per-gateway conversation session (U3): connectivity + M5
    /// conversation + M6 replay + M4 history over ONE transport. Mirrors the
    /// connection factory; `nonisolated` so the `@Sendable` closure can build
    /// transports off the main actor.
    nonisolated private static func makeConversationFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetConversationFactory {
        { gateway, _ in
            // F2: no compiled loopback default — see makeKanbanWatcherFactory.
            guard let base = gateway.endpoint else {
                return UnconfiguredConversationSession(gateway: gateway)
            }
            let transport = GatewayWebSocketTransport(
                baseURL: base,
                authentication: makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore),
                sessionFactory: makeSessionFactory(gateway: gateway, pinStore: pinStore),
                // P0.1: the conversation transport answers server→client
                // requests (approval / clarify / sudo / secret), so it — and
                // only it — advertises `client.capabilities`.
                configuration: .conversation
            )
            // #188: paged latest-first history over the SAME dashboard REST
            // credential/session construction as the cron client. Used only
            // when a chat is too long for session.history.
            let pagingSession = makeGatewayHTTPSession(gateway: gateway, pinStore: pinStore)
            let historyPager = DashboardSessionMessagesClient(
                gatewayID: gateway.id,
                baseURL: base,
                httpCredential: makeDashboardHTTPCredential(
                    gateway: gateway, credentialStore: credentialStore, pinStore: pinStore, urlSession: pagingSession),
                urlSession: pagingSession
            )
            return GatewayConversationSession(
                gatewayID: gateway.id,
                displayName: gateway.displayName,
                endpoint: gateway.endpoint,
                transport: transport,
                historyPager: historyPager
            )
        }
    }

    /// R9-T5/T6: real per-gateway management seam (cron + skills) — the
    /// `GatewayManagementClient` over its own authenticated transport
    /// (same construction as the conversation factory; connect happens in
    /// the pane's view model path via the shared client's transport).
    nonisolated private static func makeManagementSeamFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetManagementSeamFactory {
        { gateway in
            // F2: no compiled loopback default — see makeKanbanWatcherFactory.
            guard let base = gateway.endpoint else {
                return UnsupportedGatewayManagement()
            }
            let transport = GatewayWebSocketTransport(
                baseURL: base,
                authentication: makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore),
                sessionFactory: makeSessionFactory(gateway: gateway, pinStore: pinStore),
                configuration: .standard
            )
            return GatewayManagementClient(gatewayID: gateway.id, transport: transport)
        }
    }

    /// Live Ops v1 — real per-gateway `GatewayLiveOpsClient` +
    /// `GatewayApprovalClient` pair over ONE transport (mirrors the
    /// management seam factory's construction exactly). `nil` endpoint ⇒
    /// `nil` seam — the store then reports that gateway `.disconnected`
    /// without ever attempting a request (fail closed, same posture as the
    /// other per-gateway factories in this file).
    nonisolated private static func makeLiveOpsFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetLiveOpsFactory {
        { gateway in
            guard let base = gateway.endpoint else { return nil }
            let transport = GatewayWebSocketTransport(
                baseURL: base,
                authentication: makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore),
                sessionFactory: makeSessionFactory(gateway: gateway, pinStore: pinStore),
                configuration: .standard
            )
            let httpSession = makeGatewayHTTPSession(gateway: gateway, pinStore: pinStore)
            return LiveOpsGatewaySeam(
                ops: DashboardLiveOpsClient(
                    gatewayID: gateway.id, baseURL: base,
                    legacy: GatewayLiveOpsClient(gatewayID: gateway.id, transport: transport),
                    httpCredential: makeDashboardHTTPCredential(
                        gateway: gateway, credentialStore: credentialStore, pinStore: pinStore,
                        urlSession: httpSession),
                    urlSession: httpSession),
                approvals: GatewayApprovalClient(gatewayID: gateway.id, transport: transport)
            )
        }
    }

    /// True Bots Mode: real per-gateway Bot Mode chat seam — the
    /// `GatewayBotModeClient` over its own authenticated transport (same
    /// construction as the management seam factory). Slice 2: the SAME
    /// construction backs the bot-profile seam (describe/configure/create/
    /// avatar/section-registry all live on that client).
    nonisolated private static func makeBotModeChatFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetBotModeChatFactory {
        { gateway in
            guard let base = gateway.endpoint else {
                return UnsupportedBotModeChat()
            }
            let transport = GatewayWebSocketTransport(
                baseURL: base,
                authentication: makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore),
                sessionFactory: makeSessionFactory(gateway: gateway, pinStore: pinStore),
                configuration: .standard
            )
            return GatewayBotModeClient(gatewayID: gateway.id, transport: transport)
        }
    }

    /// Slice 2: real per-gateway bot profile seam (same transport shape as
    /// the Bot Mode chat seam).
    nonisolated private static func makeBotProfileFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetBotProfileFactory {
        { gateway in
            guard let base = gateway.endpoint else {
                return UnsupportedBotProfileManagement()
            }
            let transport = GatewayWebSocketTransport(
                baseURL: base,
                authentication: makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore),
                sessionFactory: makeSessionFactory(gateway: gateway, pinStore: pinStore),
                configuration: .standard
            )
            return GatewayBotModeClient(gatewayID: gateway.id, transport: transport)
        }
    }

    /// Slice 2: per-gateway room source — hosted (`groups.*`) + desktop
    /// legacy (default-profile ui_meta projection), best-effort union.
    nonisolated private static func makeRoomSourceFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetRoomSourceFactory {
        { gateway in
            guard let base = gateway.endpoint else {
                return EmptyRoomSource()
            }
            let transport = GatewayWebSocketTransport(
                baseURL: base,
                authentication: makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore),
                sessionFactory: makeSessionFactory(gateway: gateway, pinStore: pinStore),
                configuration: .standard
            )
            let client = GatewayBotModeClient(gatewayID: gateway.id, transport: transport)
            return GatewayRoomSourceAdapter(
                gatewayID: gateway.id,
                hosted: HostedRoomProvider(gatewayID: gateway.id, client: GatewayGroupsClient(gatewayID: gateway.id, transport: transport)),
                legacy: DesktopLegacyRoomProvider(gatewayID: gateway.id, transport: transport),
                profileReader: client
            )
        }
    }

    /// Slice 4: per-gateway room-command seam — `groups.*` over the shared
    /// authenticated transport, mapped to FleetCore typed failures.
    nonisolated private static func makeRoomCommandFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetRoomCommandFactory {
        { gateway in
            guard let base = gateway.endpoint else { return nil }
            let transport = GatewayWebSocketTransport(
                baseURL: base,
                authentication: makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore),
                sessionFactory: makeSessionFactory(gateway: gateway, pinStore: pinStore),
                configuration: .standard
            )
            return GatewayRoomCommandAdapter(
                gatewayID: gateway.id,
                client: GatewayGroupsClient(gatewayID: gateway.id, transport: transport))
        }
    }

    /// Slice 4: per-gateway driver-status seam (`groups.state`).
    nonisolated private static func makeRoomDriverStatusFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetRoomDriverStatusFactory {
        { gateway in
            guard let base = gateway.endpoint else { return nil }
            let transport = GatewayWebSocketTransport(
                baseURL: base,
                authentication: makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore),
                sessionFactory: makeSessionFactory(gateway: gateway, pinStore: pinStore),
                configuration: .standard
            )
            return GatewayRoomDriverStatusAdapter(gatewayID: gateway.id, transport: transport)
        }
    }

    /// Slice 5 (D19): real per-gateway RoomLink seam — the
    /// `GatewayRoomLinkClient` over its own authenticated transport (same
    /// construction as the driver-status seam factory).
    nonisolated private static func makeRoomLinkFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetRoomLinkFactory {
        { gateway in
            guard let base = gateway.endpoint else { return nil }
            let transport = GatewayWebSocketTransport(
                baseURL: base,
                authentication: makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore),
                sessionFactory: makeSessionFactory(gateway: gateway, pinStore: pinStore),
                configuration: .standard
            )
            return GatewayRoomLinkAdapter(
                gatewayID: gateway.id,
                client: GatewayRoomLinkClient(gatewayID: gateway.id, transport: transport))
        }
    }

    /// R9-T7: real per-gateway learning seam (memory graph) — the
    /// `GatewayLearningClient` over its own authenticated transport (same
    /// construction as the management seam factory).
    nonisolated private static func makeLearningSeamFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetLearningSeamFactory {
        { gateway in
            // F2: no compiled loopback default — see makeKanbanWatcherFactory.
            guard let base = gateway.endpoint else {
                return UnsupportedGatewayLearning()
            }
            let transport = GatewayWebSocketTransport(
                baseURL: base,
                authentication: makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore),
                sessionFactory: makeSessionFactory(gateway: gateway, pinStore: pinStore),
                configuration: .standard
            )
            return GatewayLearningClient(gatewayID: gateway.id, transport: transport)
        }
    }

    /// R10-T3: real per-gateway projects seam (remote file browser) —
    /// the `GatewayProjectsClient` over its own authenticated transport
    /// (same construction as the learning seam factory).
    nonisolated private static func makeProjectsSeamFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> FleetProjectsSeamFactory {
        { gateway in
            // F2: no compiled loopback default — see makeKanbanWatcherFactory.
            guard let base = gateway.endpoint else {
                return UnsupportedGatewayProjects()
            }
            let transport = GatewayWebSocketTransport(
                baseURL: base,
                authentication: makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore),
                sessionFactory: makeSessionFactory(gateway: gateway, pinStore: pinStore),
                configuration: .standard
            )
            return GatewayProjectsClient(gatewayID: gateway.id, transport: transport)
        }
    }

    /// Real per-gateway connection: authenticator (from the gateway's auth
    /// strategy) + WebSocket transport + single-gateway lifecycle. Feeds the
    /// H2 connection-health accumulator from the transport's health event
    /// stream (the ONLY feed point — probe/roster/conversation transports are
    /// deliberately not fed, so short-lived probes never skew uptime or the
    /// reconnect counter).
    /// `nonisolated` so the `@Sendable` factory closures can build transports
    /// off the main actor (only `AppEnvironment` construction is main-isolated).
    nonisolated private static func makeConnectionFactory(
        credentialStore: any CredentialStoring,
        health: any ConnectionHealthAccumulating,
        pinStore: any SynchronousPinStoring
    ) -> FleetConnectionFactory {
        { gateway, _ in
            makeConnection(gateway: gateway, credentialStore: credentialStore, health: health, pinStore: pinStore)
        }
    }

    /// Real probe connection used by the registry's `testConnection`.
    nonisolated private static func makeProbeFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> GatewayConnectionFactory {
        { gateway, _ in
            makeConnection(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore)
        }
    }

    /// Real roster session factory used by the union roster aggregation.
    nonisolated private static func makeSessionFactory(
        credentialStore: any CredentialStoring,
        pinStore: any SynchronousPinStoring
    ) -> GatewayRosterSessionFactory {
        { gateway, _ in
            makeConnection(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore)
        }
    }

    /// T3: the session factory enforcing TOFU pinning for a gateway. For
    /// https/wss endpoints the trust handler decides server-trust challenges
    /// (first use pins, later connects must match). For http/ws endpoints
    /// there is no TLS and thus no server-trust challenge — the factory is
    /// the plain one (B2's cleartext warning stays the honest signal there).
    nonisolated private static func makeSessionFactory(
        gateway: FleetGateway,
        pinStore: any SynchronousPinStoring
    ) -> any WebSocketSessionFactory {
        let scheme = gateway.endpoint?.scheme?.lowercased() ?? "http"
        guard scheme == "https" else {
            return URLSessionWebSocketSessionFactory()
        }
        return URLSessionWebSocketSessionFactory(
            trustHandler: PinningTrustHandler(
                gatewayID: gateway.id,
                pinStore: pinStore,
                approvalStore: pinStore.firstUseApprovalsOrDenyAll()))
    }

    /// Build the gateway-scoped URLSession used by credential-bearing REST
    /// calls. HTTPS calls receive the same per-gateway TOFU pin policy as the
    /// WebSocket session; an unpinned or changed certificate is rejected by
    /// the shared Keychain-backed pin store. HTTP remains explicitly
    /// cleartext and is handled by the endpoint warning policy.
    nonisolated private static func makeGatewayHTTPSession(
        gateway: FleetGateway,
        pinStore: (any SynchronousPinStoring)?
    ) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        guard gateway.endpoint?.scheme?.lowercased() == "https",
              let pinStore else {
            return URLSession(configuration: configuration)
        }
        let handler = PinningTrustHandler(
            gatewayID: gateway.id,
            pinStore: pinStore,
            approvalStore: pinStore.firstUseApprovalsOrDenyAll())
        let delegate = URLSessionPinningDelegate(trustHandler: handler)
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    nonisolated private static func makeNativeOAuthClient(
        gateway: FleetGateway,
        pinStore: (any SynchronousPinStoring)?,
        browser: any NativeOAuthBrowserPresenting,
        urlSession: URLSession? = nil
    ) -> NativeOAuthClient? {
        guard let base = gateway.endpoint else { return nil }
        return NativeOAuthClient(
            baseURL: base,
            gatewayID: gateway.id,
            tokenStore: KeychainOAuthTokenStore(),
            browser: browser,
            urlSession: urlSession ?? makeGatewayHTTPSession(gateway: gateway, pinStore: pinStore))
    }

    nonisolated private static func makeConnection(
        gateway: FleetGateway,
        credentialStore: any CredentialStoring,
        health: (any ConnectionHealthAccumulating)? = nil,
        pinStore: (any SynchronousPinStoring)? = nil
    ) -> any GatewayRosterSession {
        // F2: no compiled loopback default. A gateway row with no endpoint
        // gets the honest not-configured roster-session stub — every caller
        // (probe, union-roster, lifecycle factories) consumes the same
        // seam, and connect()/reads fail closed with a not-configured
        // classification instead of probing a phantom localhost.
        guard let base = gateway.endpoint else {
            return UnconfiguredRosterSession(gateway: gateway)
        }
        let sessionFactory: any WebSocketSessionFactory
        if let pinStore {
            sessionFactory = makeSessionFactory(gateway: gateway, pinStore: pinStore)
        } else {
            sessionFactory = URLSessionWebSocketSessionFactory()
        }
        let transport = GatewayWebSocketTransport(
            baseURL: base,
            authentication: makeAuthenticator(gateway: gateway, credentialStore: credentialStore, pinStore: pinStore),
            sessionFactory: sessionFactory,
            configuration: makeTransportConfiguration()
        )
        if let health {
            // H2: feed the accumulator from this transport's lifecycle events
            // for the lifetime of the connection (the stream never finishes).
            let events = transport.subscribeToHealthEvents()
            let gatewayID = gateway.id
            Task { [health] in
                for await event in events {
                    await health.record(event, for: gatewayID)
                }
            }
        }
        return SingleGatewayConnection(
            gatewayID: gateway.id,
            displayName: gateway.displayName,
            endpoint: gateway.endpoint,
            transport: transport
        )
    }

    /// Transport knobs. `HERMES_FLEET_PING_INTERVAL_SECONDS` (any config)
    /// overrides the heartbeat interval so the H2 UI test can assert ping RTT
    /// deterministically on a short-lived connection (the current LAN relay
    /// drops sockets at ~30s; a 2s heartbeat renders RTT within seconds).
    /// Test-support knob only — never a product feature.
    nonisolated private static func makeTransportConfiguration() -> TransportConfiguration {
        let env = ProcessInfo.processInfo.environment
        if let raw = env["HERMES_FLEET_PING_INTERVAL_SECONDS"], let seconds = Double(raw), seconds > 0 {
            return TransportConfiguration(
                pingInterval: .milliseconds(Int64(seconds * 1000)),
                livenessTiming: .standard,
                connectTimeout: .seconds(15),
                requestTimeout: .seconds(120)
            )
        }
        return .standard
    }

    /// Authenticator honoring the gateway's configured auth strategy
    /// (synthesis §11). Credentials (loopback + session tokens) are loaded
    /// from the SAME `CredentialStoring` the U2 UI writes via saveCredential,
    /// so a UI-entered credential actually authenticates against a live
    /// gateway (L1 fix: store split + dead ticket minter).
    nonisolated private static func makeAuthenticator(
        gateway: FleetGateway,
        credentialStore: any CredentialStoring,
        pinStore: (any SynchronousPinStoring)? = nil
    ) -> any AuthenticationProviding {
        let sessionStore = FleetServiceGraph.sharedSessionStore
        // F2: no compiled loopback default — a nil endpoint flows through as
        // a nil baseURL and the authenticator fails closed with
        // `.notConfigured` (never a phantom loopback mint).
        let base = gateway.endpoint
        let urlSession = makeGatewayHTTPSession(gateway: gateway, pinStore: pinStore)
        switch gateway.authConfiguration.strategy {
        case .none:
            return GatewayAuthenticator(gatewayID: gateway.id, strategy: .none, urlSession: urlSession)
        case .loopbackToken:
            return GatewayAuthenticator(
                gatewayID: gateway.id,
                strategy: .loopbackToken,
                credentialStore: credentialStore,
                urlSession: urlSession
            )
        case .sessionToken, .bearerToken:
            return GatewayAuthenticator(
                gatewayID: gateway.id,
                strategy: gateway.authConfiguration.strategy,
                credentialStore: credentialStore,
                baseURL: base,
                urlSession: urlSession
            )
        case .deviceCredential:
            return GatewayAuthenticator(
                gatewayID: gateway.id,
                strategy: .deviceCredential,
                credentialStore: credentialStore,
                baseURL: base,
                urlSession: urlSession,
                sessionStore: sessionStore
            )
        case .usernamePassword:
            return GatewayAuthenticator(
                gatewayID: gateway.id,
                strategy: .usernamePassword,
                credentialStore: credentialStore,
                baseURL: base,
                urlSession: urlSession,
                sessionStore: sessionStore
            )
        case .oauthNative:
            let nativeOAuthClient = makeNativeOAuthClient(
                gateway: gateway,
                pinStore: pinStore,
                browser: UnavailableNativeOAuthBrowser(),
                urlSession: urlSession)
            return GatewayAuthenticator(
                gatewayID: gateway.id,
                strategy: .oauthNative,
                nativeOAuthClient: nativeOAuthClient,
                baseURL: base,
                urlSession: urlSession
            )
        }
    }

    /// Where the file-backed cache store lives. The `HermesFleetCache`
    /// directory must keep existing (fresh-install detection relies on it);
    /// recovery moves files inside it and never touches the directory itself.
    static func defaultCacheStoreURL() -> URL {
        cacheDirectoryURL().appendingPathComponent("cache.store")
    }

    /// Keep the launch store on the cache's removal fence in every graph mode.
    static func makeLaunchCache(for cache: SwiftDataCacheStore?) -> any FleetLaunchCaching {
        if let cache {
            return SwiftDataLaunchCacheStore(container: cache.container, writeFence: cache.writeFence)
        }
        return EmergencyCacheStore()
    }

    /// File-backed SwiftData cache in Application Support, with the store's
    /// NSFileProtectionComplete + backup-exclusion (synthesis §12). Also
    /// serves as the H2 health-stats store and the durable gateway registry.
    ///
    /// P0.4b failure policy: if the store cannot be opened, the old files are
    /// quarantined, the saved-gateway rows are salvaged into a fresh store,
    /// and only if no file-backed store can be created does the session run
    /// in memory. The returned report (nil on a normal launch) feeds the
    /// diagnostics ring and the non-blocking UI notices.
    static func makeFileBackedCache(
        storeURL: URL = defaultCacheStoreURL(),
        faults: CacheOpenFaultInjection = []
    ) -> (store: any CacheStoring & GatewayRecordStoring & HealthStatsStoring, persistentCache: SwiftDataCacheStore?, recovery: LocalCacheRecoveryReport?) {
        do {
            let opened = try SwiftDataCacheStore.openWithRecovery(storeURL: storeURL, faults: faults)
            return (opened.store, opened.store, opened.recovery)
        } catch {
            // A resource or schema failure must not trap the composition root.
            // This final store needs no ModelContainer. Previously salvaged
            // rows cannot be restored here; report that loss honestly.
            let failed = (error as? CacheOpenError)?.report
            let report = LocalCacheRecoveryReport(
                outcome: failed?.outcome ?? .inMemoryFallback,
                registry: failed?.registry == .nothingToRestore ? .nothingToRestore : .lost,
                failureType: String(describing: type(of: error)))
            return (EmergencyCacheStore(), nil, report)
        }
    }
}

/// Authenticator construction only refreshes an existing token pair; opening
/// the browser is explicitly initiated from the gateway authentication UI.
private struct UnavailableNativeOAuthBrowser: NativeOAuthBrowserPresenting {
    func presentAuthorizeURL(_ url: URL) async throws {
        throw NativeOAuthError.internalError("Start native sign-in from gateway settings")
    }
}
