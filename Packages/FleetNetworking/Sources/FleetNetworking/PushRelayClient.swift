import Foundation
import FleetCore

/// The push relay's registration API (integrations/hermes-push-relay,
/// `openapi.yaml`): `POST /v1/register` and `DELETE /v1/register/{id}`.
///
/// The relay is content-blind and holds the APNs key; the app only registers
/// its device token here. Requests are JSON over https, bounded in time and
/// response size, and nothing from a request or response reaches an error.
public struct PushRelayClient: PushRelayRegistering {
    static let maxResponseBytes = 4 * 1024
    private let urlSession: URLSession

    public init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    public func register(
        relayURL: URL,
        deviceToken: String,
        environment: PushEnvironment,
        bundleID: String,
        relayKeyID: String,
        capability: String?
    ) async throws -> PushRelayRegistration {
        guard let base = PushRelayURL.parse(relayURL.absoluteString) else { throw PushRelayError.invalidRelayURL }
        var request = URLRequest(url: base.appendingPathComponent("v1/register"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let capability {
            request.setValue("Bearer \(capability)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "device_token": deviceToken,
            "environment": environment.rawValue,
            "bundle_id": bundleID,
            "relay_key_id": relayKeyID,
        ], options: [.sortedKeys])

        let (data, status) = try await send(request)
        switch status {
        case 200, 201:
            guard data.count <= Self.maxResponseBytes,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let deviceID = object["relay_device_id"] as? String, Self.isRelayDeviceID(deviceID),
                  let expires = object["expires_at"] as? NSNumber else {
                throw PushRelayError.malformedResponse
            }
            let issued = object["send_capability"] as? String
            if status == 201 {
                guard let issued, Self.isCapability(issued) else { throw PushRelayError.malformedResponse }
            }
            return PushRelayRegistration(
                relayDeviceID: deviceID,
                expiresAt: Date(timeIntervalSince1970: expires.doubleValue),
                sendCapability: status == 201 ? issued : nil)
        case 401, 403:
            throw PushRelayError.unauthorized
        case 429:
            throw PushRelayError.rateLimited
        case 500...599:
            throw PushRelayError.unreachable
        default:
            throw PushRelayError.rejected(status: status)
        }
    }

    public func unregister(relayURL: URL, relayDeviceID: String, capability: String) async throws {
        guard let base = PushRelayURL.parse(relayURL.absoluteString) else { throw PushRelayError.invalidRelayURL }
        guard Self.isRelayDeviceID(relayDeviceID) else { throw PushRelayError.rejected(status: 400) }
        var request = URLRequest(url: base.appendingPathComponent("v1/register/\(relayDeviceID)"))
        request.httpMethod = "DELETE"
        request.timeoutInterval = 10
        request.setValue("Bearer \(capability)", forHTTPHeaderField: "Authorization")
        let (_, status) = try await send(request)
        switch status {
        case 200...299, 404: return
        case 401, 403: throw PushRelayError.unauthorized
        case 429: throw PushRelayError.rateLimited
        case 500...599: throw PushRelayError.unreachable
        default: throw PushRelayError.rejected(status: status)
        }
    }

    private func send(_ request: URLRequest) async throws -> (Data, Int) {
        do {
            let (data, response) = try await urlSession.boundedData(for: request, limit: Self.maxResponseBytes)
            guard let http = response as? HTTPURLResponse else { throw PushRelayError.malformedResponse }
            return (data, http.statusCode)
        } catch let error as PushRelayError {
            throw error
        } catch {
            throw PushRelayError.unreachable
        }
    }

    static func isRelayDeviceID(_ value: String) -> Bool {
        value.count == 22 && value.utf8.allSatisfy(isBase64URLByte)
    }

    static func isCapability(_ value: String) -> Bool {
        (32...128).contains(value.count) && value.utf8.allSatisfy(isBase64URLByte)
    }

    private static func isBase64URLByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"):
            return true
        default:
            return false
        }
    }
}

/// One gateway's Fleet Live Reporting push routes
/// (integrations/hermes-liveops: `POST /api/plugins/fleet-liveops/push/register`,
/// `DELETE .../push/register/{id}`), authenticated like the snapshot route.
public struct DashboardPushRegistrationClient: PushGatewayRegistering {
    static let maxResponseBytes = 4 * 1024
    private let baseURL: URL
    private let credential: @Sendable () async throws -> KanbanEventStreamClient.HTTPCredential
    private let urlSession: URLSession

    public init(baseURL: URL,
                httpCredential: @escaping @Sendable () async throws -> KanbanEventStreamClient.HTTPCredential,
                urlSession: URLSession = .shared) {
        self.baseURL = baseURL
        self.credential = httpCredential
        self.urlSession = urlSession
    }

    public func register(_ registration: PushGatewayRegistrationRequest) async throws -> String {
        var request = try await authorizedRequest(path: "api/plugins/fleet-liveops/push/register")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "relay_url": registration.relayURL.absoluteString,
            "relay_device_id": registration.relayDeviceID,
            "send_capability": registration.sendCapability,
            "device_public_key": registration.devicePublicKey,
            "key_id": registration.keyID,
            "label": registration.label,
        ], options: [.sortedKeys])
        let (data, status) = try await send(request)
        switch status {
        case 200, 201:
            guard data.count <= Self.maxResponseBytes,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = object["id"] as? String, Self.isLocalID(id) else {
                throw PushGatewayRegistrationError.unreachable
            }
            return id
        case 409:
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw code == "key_id_in_use" ? PushGatewayRegistrationError.keyIDInUse
                : PushGatewayRegistrationError.tooManyDevices
        default:
            throw Self.map(status)
        }
    }

    public func unregister(registrationID: String) async throws {
        guard Self.isLocalID(registrationID) else { return }
        var request = try await authorizedRequest(path: "api/plugins/fleet-liveops/push/register/\(registrationID)")
        request.httpMethod = "DELETE"
        let (_, status) = try await send(request)
        switch status {
        case 200...299, 404: return
        default: throw Self.map(status)
        }
    }

    private func authorizedRequest(path: String) async throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 10
        let resolved: KanbanEventStreamClient.HTTPCredential
        do {
            resolved = try await credential()
        } catch {
            throw PushGatewayRegistrationError.authFailed
        }
        switch resolved {
        case .none: break
        case .sessionTokenHeader(let token): request.setValue(token, forHTTPHeaderField: "X-Hermes-Session-Token")
        case .cookie(let cookie): request.setValue(cookie.headerValue, forHTTPHeaderField: "Cookie")
        case .bearer(let token): request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, Int) {
        do {
            let (data, response) = try await urlSession.boundedData(for: request, limit: Self.maxResponseBytes)
            guard let http = response as? HTTPURLResponse else { throw PushGatewayRegistrationError.unreachable }
            return (data, http.statusCode)
        } catch let error as PushGatewayRegistrationError {
            throw error
        } catch {
            throw PushGatewayRegistrationError.unreachable
        }
    }

    private static func map(_ status: Int) -> PushGatewayRegistrationError {
        switch status {
        case 401, 403: return .authFailed
        case 404, 405: return .pluginMissing
        case 503: return .pushUnavailable
        case 500...599: return .unreachable
        default: return .rejected(status: status)
        }
    }

    static func isLocalID(_ value: String) -> Bool {
        value.count == 12 && value.utf8.allSatisfy { byte in
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
        }
    }
}
