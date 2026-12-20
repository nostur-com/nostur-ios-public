import Foundation
import NostrEssentials

struct HiveTalkAccess {
    static let key = "hivetalk-early-access"
    let enabled: Bool

    static var current: Self {
#if DEBUG
        Self(enabled: true)
#else
        release()
#endif
    }

    static func release(defaults: UserDefaults = .standard) -> Self {
        Self(enabled: defaults.bool(forKey: key))
    }

    var liveKinds: Set<Int> { enabled ? [30311, 30312, 30313] : [30311] }

    func room(_ link: String) -> HiveTalk? {
        enabled ? HiveTalk(link) : nil
    }
}

struct HiveTalk: Identifiable, Equatable {
    let id: String

    init?(_ link: String) {
        guard let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", parts.host?.lowercased() == "honey.hivetalk.org",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              parts.percentEncodedPath.hasPrefix("/meet/") else { return nil }
        var path = String(parts.percentEncodedPath.dropFirst(6))
        if path.last == "/" { path.removeLast() }
        guard let name = path.removingPercentEncoding, !name.isEmpty, name != ".", name != "..",
              name.lowercased() != "login", !name.contains("/"), !name.contains("\\"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        id = name
    }

    struct JoinError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct Credentials: Decodable {
        let token: String
        let url: String
    }

    static let endpoint = URL(string: "https://relay.hivetalk.org/api/get-token")!

    @MainActor
    func request(name: String, account: CloudAccount?) async throws -> URLRequest {
        var event = NEvent(content: "")
        event.kind = .custom(27235)
        event.tags = [NostrTag(["method", "POST"]), NostrTag(["u", Self.endpoint.absoluteString]),
                      NostrTag(["nonce", UUID().uuidString.lowercased()])]
        var attributes = ["petname": name]
        let signed: NEvent
        if let account {
            attributes["npub"] = account.npub
            event.publicKey = account.publicKey
            signed = try await signPreparedEvent(event.withId(), account: account)
        } else {
            attributes["guest"] = "true"
            attributes["ephemeral"] = "true"
            signed = try event.sign(Keys.newKeys())
        }
        attributes["signed_event"] = signed.eventJson()
        var request = URLRequest(url: Self.endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "roomName": id, "participantName": name, "pubkey": signed.publicKey, "attributes": attributes
        ])
        return request
    }

    @MainActor
    func credentials(name: String, account: CloudAccount?) async throws -> Credentials {
        let request = try await request(name: name, account: account)
        try Task.checkCancellation()
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return try Self.decode(data, status: (response as? HTTPURLResponse)?.statusCode)
    }

    static func decode(_ data: Data, status: Int?) throws -> Credentials {
        struct Denial: Decodable { let reason: String }
        if status == 402 || status == 403 {
            switch try? JSONDecoder().decode(Denial.self, from: data).reason {
            case "room_not_registered":
                throw JoinError(message: String(localized: "HiveTalk requires a permanent room for native apps. Temporary rooms can’t be joined in Nostur."))
            case "subscription_required", "subscription_expired", "free_quota_exceeded":
                throw JoinError(message: String(localized: "The room owner needs an active HiveTalk subscription for native access. Guests don’t need a subscription."))
            default: break
            }
        }
        switch status {
        case 200:
            let result = try JSONDecoder().decode(Credentials.self, from: data)
            guard !result.token.isEmpty, let server = URLComponents(string: result.url),
                  server.scheme == "wss", server.host != nil else { throw URLError(.badServerResponse) }
            return result
        case 401, 403, 423: throw JoinError(message: String(localized: "HiveTalk denied access. The room may be locked or require an invitation."))
        case 404, 410: throw JoinError(message: String(localized: "This HiveTalk room was not found or has expired."))
        default: throw JoinError(message: String(localized: "HiveTalk could not issue a room token. Try again later."))
        }
    }
}
