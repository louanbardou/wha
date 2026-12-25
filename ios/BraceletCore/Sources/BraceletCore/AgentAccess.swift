import Foundation

/// The key an agent presents to read the account's journal and pick up its tasks. The server only returns it
/// when it is created; the app never writes it anywhere.
public enum AgentAccessError: LocalizedError, Equatable {
    case offline, signIn, notReady
    case server(Int)

    public var errorDescription: String? {
        switch self {
        case .offline: return "No connection. Try again once you are online."
        case .signIn: return "The server refused the sign-in. Sign in again."
        case .notReady: return "The server isn’t ready yet. Try again in a few minutes."
        case .server(let code): return "The server couldn’t answer (code \(code))."
        }
    }
}

public struct AgentAccessClient: Sendable {
    public static let defaultBase = ServerConfig.api
    public let base: URL
    private let session: URLSession

    public init(base: URL = AgentAccessClient.defaultBase, session: URLSession = URLSession(configuration: .ephemeral)) {
        self.base = base
        self.session = session
    }

    public func statusRequest(token: String) -> URLRequest { request("agent", method: "GET", token: token) }
    public func createRequest(token: String) -> URLRequest { request("agent", method: "POST", token: token) }
    public func deleteRequest(token: String) -> URLRequest { request("agent/delete", method: "POST", token: token) }

    /// Does a key exist?
    public func isSet(token: String) async throws -> Bool { try Self.isSet(await send(statusRequest(token: token))) }

    /// Creates a key; the previous one stops working.
    public func create(token: String) async throws -> String { try Self.key(await send(createRequest(token: token))) }

    public func delete(token: String) async throws {
        guard try Self.isSet(await send(deleteRequest(token: token))) == false else { throw AgentAccessError.server(200) }
    }

    static func isSet(_ reply: [String: Any]) throws -> Bool {
        guard let value = reply["set"] as? Bool else { throw AgentAccessError.server(200) }
        return value
    }

    static func key(_ reply: [String: Any]) throws -> String {
        guard let key = reply["key"] as? String, key.hasPrefix("wha_"), key.count > 4 else { throw AgentAccessError.server(200) }
        return key
    }

    static func reply(status: Int, data: Data) throws -> [String: Any] {
        switch status {
        case 200: if let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { return value }
        case 401: throw AgentAccessError.signIn
        case 503: throw AgentAccessError.notReady
        default: break
        }
        throw AgentAccessError.server(status)
    }

    private func send(_ request: URLRequest) async throws -> [String: Any] {
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch { throw AgentAccessError.offline }
        return try Self.reply(status: (response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
    }

    private func request(_ path: String, method: String, token: String) -> URLRequest {
        var r = URLRequest(url: base.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData,
                           timeoutInterval: 30)
        r.httpMethod = method
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if method == "POST" {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = Data("{}".utf8)
        }
        return r
    }
}

public enum AgentInstructions {
    public static func text(key: String) -> String {
        """
        Connect to my wha. account now.
        MCP server: https://\(ServerConfig.host)/wha/mcp (same Authorization header).
        To confirm, call its whats_new tool right now: the wha. app waits for that call. Then tell me "wha is connected", or what stopped you. Call it again every few minutes.
        My journal (read only): GET https://\(ServerConfig.host)/wha/ia/
        Its answer documents the routes.
        My tasks: GET https://\(ServerConfig.host)/wha/tasks/next
        200 gives one task, 204 means none. Check every 30 to 60 s and send a User-Agent header.
        Header for every request:
        Authorization: Bearer \(key)
        """
    }

    /// On screen the key stays hidden: it only leaves through the copy action.
    public static func masked(key: String) -> String { String(key.prefix(8)) + "••••••••" }
}
