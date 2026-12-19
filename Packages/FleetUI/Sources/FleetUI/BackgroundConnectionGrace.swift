import Foundation

/// Speed batch: a short grace window before backgrounding tears every gateway
/// socket down.
///
/// Before this, a quick switch to another app (copy a code, glance at a
/// message) closed every WebSocket at once, so coming back always paid a full
/// reconnect, a fresh ticket and a roster pass. With the grace window the
/// sockets stay open for a few seconds under a system background task; a
/// return inside the window finds them still connected and the foreground
/// restore skips them. Anything longer, or the system ending the background
/// task early, falls through to the same suspension as before.
///
/// Drafts are flushed the moment the app leaves the foreground, so the grace
/// window never delays saving what the user typed.
@MainActor
public final class BackgroundConnectionGrace {
    /// Starts an OS background task and returns a function that ends it. The
    /// closure it receives runs if the system expires the task early.
    public typealias BackgroundTaskStarter =
        @MainActor (_ onExpiration: @escaping @MainActor @Sendable () -> Void) -> (@MainActor () -> Void)
    public typealias Sleeper = @Sendable (Duration) async throws -> Void

    /// Short enough to stay well inside the system's background-task allowance.
    public static let defaultWindow: Duration = .seconds(25)

    private let window: Duration
    private let sleep: Sleeper
    private let startBackgroundTask: BackgroundTaskStarter
    private var pendingSuspension: Task<Void, Never>?
    private var endBackgroundTask: (@MainActor () -> Void)?
    private var generation: UInt64 = 0

    public init(
        window: Duration = BackgroundConnectionGrace.defaultWindow,
        sleep: @escaping Sleeper = { try await Task.sleep(for: $0) },
        startBackgroundTask: @escaping BackgroundTaskStarter = { _ in {} }
    ) {
        self.window = window
        self.sleep = sleep
        self.startBackgroundTask = startBackgroundTask
    }

    /// True while sockets are being held open for a quick return.
    public var isHolding: Bool { pendingSuspension != nil }

    /// The app moved to the background. `suspend` runs once the window
    /// elapses (or the system expires the background task), unless the app
    /// returns first.
    public func enterBackground(suspend: @escaping @MainActor @Sendable () -> Void) {
        cancelWindow()
        generation &+= 1
        let current = generation
        endBackgroundTask = startBackgroundTask { [weak self] in
            self?.finish(generation: current, suspend: suspend)
        }
        let window = self.window
        let sleep = self.sleep
        pendingSuspension = Task { [weak self] in
            do {
                try await sleep(window)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.finish(generation: current, suspend: suspend)
        }
    }

    /// The app is visible again before the window ran out: keep the sockets.
    public func returnToForeground() {
        generation &+= 1
        cancelWindow()
    }

    private func finish(generation expected: UInt64, suspend: @MainActor () -> Void) {
        guard expected == generation, pendingSuspension != nil else { return }
        pendingSuspension?.cancel()
        pendingSuspension = nil
        suspend()
        endTask()
    }

    private func cancelWindow() {
        pendingSuspension?.cancel()
        pendingSuspension = nil
        endTask()
    }

    private func endTask() {
        let end = endBackgroundTask
        endBackgroundTask = nil
        end?()
    }
}
