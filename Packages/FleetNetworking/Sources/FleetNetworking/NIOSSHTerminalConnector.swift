import Foundation
import CryptoKit
import NIOCore
import NIOPosix
import NIOSSH
import FleetCore

/// Opens an interactive shell over SSH with the device's Ed25519 key
/// (swift-nio-ssh). Host keys are checked through the caller's
/// `checkHostKey` before the login is sent; nothing is accepted silently.
///
/// Only public-key login is offered: the device key is the one credential
/// this client holds, and passwords are never asked for or stored.
public struct NIOSSHTerminalConnector: TerminalConnecting {
    public init() {}

    public func connect(
        _ request: TerminalConnectRequest,
        privateKey: Data,
        checkHostKey: @escaping @Sendable (String) async -> Bool
    ) async throws -> any TerminalSession {
        let key: Curve25519.Signing.PrivateKey
        do {
            key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKey)
        } catch {
            throw TerminalConnectionError.identityUnavailable
        }
        let outcome = SSHConnectOutcome()
        let userAuth = DeviceKeyAuthenticationDelegate(
            username: request.settings.username,
            privateKey: NIOSSHPrivateKey(ed25519Key: key),
            outcome: outcome
        )
        let serverAuth = HostKeyCheckDelegate(check: checkHostKey, outcome: outcome)

        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(TerminalHostRules.connectTimeoutSeconds))
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let ssh = NIOSSHHandler(
                        role: .client(.init(userAuthDelegate: userAuth, serverAuthDelegate: serverAuth)),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    )
                    try channel.pipeline.syncOperations.addHandler(ssh)
                    try channel.pipeline.syncOperations.addHandler(CloseOnErrorHandler())
                }
            }

        let connection: Channel
        do {
            connection = try await bootstrap.connect(host: request.settings.host, port: request.settings.port).get()
        } catch {
            throw Self.mapError(error, outcome: outcome)
        }

        let (events, continuation) = AsyncStream<TerminalSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        do {
            let shell = try await withThrowingTaskGroup(of: Channel.self) { group in
                group.addTask {
                    try await Self.openShell(on: connection, request: request, continuation: continuation).get()
                }
                group.addTask {
                    // The login can include the user's host-key decision, so
                    // allow longer than the TCP connect for the whole setup.
                    try await Task.sleep(for: .seconds(TerminalHostRules.connectTimeoutSeconds * 8))
                    throw TerminalConnectionError.timedOut
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw TerminalConnectionError.unreachable }
                return first
            }
            return NIOSSHTerminalSession(connection: connection, shell: shell, events: events)
        } catch {
            continuation.finish()
            connection.close(promise: nil)
            throw Self.mapError(error, outcome: outcome)
        }
    }

    private static func openShell(
        on connection: Channel,
        request: TerminalConnectRequest,
        continuation: AsyncStream<TerminalSessionEvent>.Continuation
    ) -> EventLoopFuture<Channel> {
        connection.eventLoop.flatSubmit {
            let promise = connection.eventLoop.makePromise(of: Channel.self)
            do {
                let ssh = try connection.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(promise, channelType: .session) { child, channelType in
                    guard channelType == .session else {
                        return child.eventLoop.makeFailedFuture(TerminalConnectionError.shellRefused)
                    }
                    return child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(
                            ShellChannelHandler(request: request, continuation: continuation)
                        )
                    }
                }
            } catch {
                promise.fail(error)
            }
            return promise.futureResult
        }
    }

    /// Turn whatever went wrong into the few cases the screen explains.
    static func mapError(_ error: any Error, outcome: SSHConnectOutcome) -> TerminalConnectionError {
        if outcome.hostKeyRejected { return .hostKeyRejected }
        if outcome.authenticationFailed { return .authenticationFailed }
        if let known = error as? TerminalConnectionError { return known }
        if let channelError = error as? ChannelError, case .connectTimeout = channelError { return .timedOut }
        return .unreachable
    }
}

/// Records why a connection attempt stopped, so a closed channel can be
/// explained as a rejected host key or a refused login.
final class SSHConnectOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var rejectedHostKey = false
    private var failedAuthentication = false

    var hostKeyRejected: Bool { lock.withLock { rejectedHostKey } }
    var authenticationFailed: Bool { lock.withLock { failedAuthentication } }

    func markHostKeyRejected() { lock.withLock { rejectedHostKey = true } }
    func markAuthenticationFailed() { lock.withLock { failedAuthentication = true } }
}

/// Offers the device key once. When the server does not take public keys,
/// or refuses the key, there is nothing else to offer.
final class DeviceKeyAuthenticationDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private let privateKey: NIOSSHPrivateKey
    private let outcome: SSHConnectOutcome
    private let lock = NSLock()
    private var offered = false

    init(username: String, privateKey: NIOSSHPrivateKey, outcome: SSHConnectOutcome) {
        self.username = username
        self.privateKey = privateKey
        self.outcome = outcome
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        let firstOffer = lock.withLock { () -> Bool in
            defer { offered = true }
            return !offered
        }
        guard firstOffer, availableMethods.contains(.publicKey) else {
            outcome.markAuthenticationFailed()
            nextChallengePromise.succeed(nil)
            return
        }
        nextChallengePromise.succeed(
            NIOSSHUserAuthenticationOffer(
                username: username,
                serviceName: "",
                offer: .privateKey(.init(privateKey: privateKey))
            )
        )
    }
}

/// Hands the server's key fingerprint to the caller and only goes on when
/// the caller says yes.
final class HostKeyCheckDelegate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let check: @Sendable (String) async -> Bool
    private let outcome: SSHConnectOutcome

    init(check: @escaping @Sendable (String) async -> Bool, outcome: SSHConnectOutcome) {
        self.check = check
        self.outcome = outcome
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let line = String(openSSHPublicKey: hostKey)
        guard let fingerprint = TerminalHostKeyRules.fingerprint(openSSHPublicKey: line) else {
            outcome.markHostKeyRejected()
            validationCompletePromise.fail(TerminalConnectionError.hostKeyRejected)
            return
        }
        let check = self.check
        let outcome = self.outcome
        Task {
            if await check(fingerprint) {
                validationCompletePromise.succeed(())
            } else {
                outcome.markHostKeyRejected()
                validationCompletePromise.fail(TerminalConnectionError.hostKeyRejected)
            }
        }
    }
}

/// Closes the connection on any pipeline error instead of leaving it open.
final class CloseOnErrorHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = Any

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }
}

/// The shell channel: asks for a terminal and a shell, then passes every
/// byte from the server to the session's event stream.
final class ShellChannelHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private let request: TerminalConnectRequest
    private let continuation: AsyncStream<TerminalSessionEvent>.Continuation
    private var exitStatus: Int?
    private var finished = false

    init(request: TerminalConnectRequest, continuation: AsyncStream<TerminalSessionEvent>.Continuation) {
        self.request = request
        self.continuation = continuation
    }

    func channelActive(context: ChannelHandlerContext) {
        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: TerminalHostRules.terminalType,
            terminalCharacterWidth: request.columns,
            terminalRowHeight: request.rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        )
        context.triggerUserOutboundEvent(pty, promise: nil)
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = message.data else { return }
        switch message.type {
        case .channel, .stdErr:
            continuation.yield(.output(Data(buffer.readableBytesView)))
        default:
            break
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let status as SSHChannelRequestEvent.ExitStatus:
            exitStatus = status.exitStatus
        case is ChannelFailureEvent:
            // The server refused the terminal or the shell.
            context.close(promise: nil)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        finish()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        continuation.yield(.closed(exitStatus: exitStatus))
        continuation.finish()
    }
}

/// A live shell. Writes and resizes go straight to the SSH channel, which is
/// safe to use from any thread.
final class NIOSSHTerminalSession: TerminalSession {
    let events: AsyncStream<TerminalSessionEvent>
    private let connection: Channel
    private let shell: Channel

    init(connection: Channel, shell: Channel, events: AsyncStream<TerminalSessionEvent>) {
        self.connection = connection
        self.shell = shell
        self.events = events
        shell.closeFuture.whenComplete { [connection] _ in
            connection.close(promise: nil)
        }
    }

    func send(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        var buffer = shell.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        shell.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)), promise: nil)
    }

    func resize(columns: Int, rows: Int) {
        let size = TerminalHostRules.clampedSize(columns: columns, rows: rows)
        let change = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: size.columns,
            terminalRowHeight: size.rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0
        )
        shell.triggerUserOutboundEvent(change, promise: nil)
    }

    func close() {
        shell.close(promise: nil)
        connection.close(promise: nil)
    }
}
