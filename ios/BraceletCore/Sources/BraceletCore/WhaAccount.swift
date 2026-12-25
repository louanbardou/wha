import CommonCrypto
import CryptoKit
import Foundation

/// wha. account: same derivation as the desktop app. The password never leaves
/// the device: only `auth`, derived from the derived key, is sent to the service.
public enum WhaKey {
    public static let cost = 1 << 15
    public static let blockSize = 8

    /// - Returns: `key` encrypts the account's data; `auth` (hexadecimal) proves the password.
    public static func derive(password: String, saltHex: String) -> (key: Data, auth: String)? {
        guard let salt = Data(hex: saltHex), !salt.isEmpty else { return nil }
        let normalized = Data(password.precomposedStringWithCompatibilityMapping.utf8)
        let k = scrypt(password: normalized, salt: salt, n: cost, r: blockSize, p: 1, length: 64)
        let mac = HMAC<SHA256>.authenticationCode(for: Data("wha-auth".utf8), using: SymmetricKey(data: k.suffix(32)))
        return (Data(k.prefix(32)), Data(mac).hexString)
    }

    public static func newSalt() -> String {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }).hexString
    }

    static func pbkdf2(password: Data, salt: Data, length: Int) -> Data {
        var out = [UInt8](repeating: 0, count: length)
        let p = password.map { CChar(bitPattern: $0) }, s = [UInt8](salt)
        _ = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p, p.count, s, s.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 1, &out, length)
        return Data(out)
    }

    /// RFC 7914.
    public static func scrypt(password: Data, salt: Data, n: Int, r: Int, p: Int, length: Int) -> Data {
        let words = 32 * r
        var b = [UInt8](pbkdf2(password: password, salt: salt, length: p * 128 * r))
        var v = [UInt32](repeating: 0, count: words * n)
        var x = [UInt32](repeating: 0, count: words)
        var y = [UInt32](repeating: 0, count: words)
        for lane in 0..<p {
            let start = lane * 128 * r
            for i in 0..<words {
                let o = start + 4 * i
                x[i] = UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
            }
            x.withUnsafeMutableBufferPointer { x in
                y.withUnsafeMutableBufferPointer { y in
                    v.withUnsafeMutableBufferPointer { v in
                        let x = x.baseAddress!, y = y.baseAddress!, v = v.baseAddress!
                        for i in 0..<n {
                            (v + i * words).update(from: x, count: words)
                            blockMix(x, y, r)
                        }
                        for _ in 0..<n {
                            let j = Int(x[(2 * r - 1) * 16]) & (n - 1)
                            for k in 0..<words { x[k] ^= v[j * words + k] }
                            blockMix(x, y, r)
                        }
                    }
                }
            }
            for i in 0..<words {
                let o = start + 4 * i
                for byte in 0..<4 { b[o + byte] = UInt8(truncatingIfNeeded: x[i] >> (8 * byte)) }
            }
        }
        return pbkdf2(password: password, salt: Data(b), length: length)
    }

    /// B (2r blocks of 64 bytes) replaced by BlockMix(B); `y` is the scratch buffer.
    private static func blockMix(_ b: UnsafeMutablePointer<UInt32>, _ y: UnsafeMutablePointer<UInt32>, _ r: Int) {
        var t = [UInt32](repeating: 0, count: 16)
        t.withUnsafeMutableBufferPointer { t in
            let t = t.baseAddress!
            t.update(from: b + (2 * r - 1) * 16, count: 16)
            for i in 0..<(2 * r) {
                for k in 0..<16 { t[k] ^= b[i * 16 + k] }
                salsa8(t)
                (y + ((i / 2) + (i & 1) * r) * 16).update(from: t, count: 16)
            }
        }
        b.update(from: y, count: 32 * r)
    }

    private static func salsa8(_ b: UnsafeMutablePointer<UInt32>) {
        var x0 = b[0], x1 = b[1], x2 = b[2], x3 = b[3], x4 = b[4], x5 = b[5], x6 = b[6], x7 = b[7]
        var x8 = b[8], x9 = b[9], x10 = b[10], x11 = b[11], x12 = b[12], x13 = b[13], x14 = b[14], x15 = b[15]
        @inline(__always) func r(_ v: UInt32, _ n: UInt32) -> UInt32 { (v << n) | (v >> (32 - n)) }
        for _ in 0..<4 {
            x4 ^= r(x0 &+ x12, 7); x8 ^= r(x4 &+ x0, 9); x12 ^= r(x8 &+ x4, 13); x0 ^= r(x12 &+ x8, 18)
            x9 ^= r(x5 &+ x1, 7); x13 ^= r(x9 &+ x5, 9); x1 ^= r(x13 &+ x9, 13); x5 ^= r(x1 &+ x13, 18)
            x14 ^= r(x10 &+ x6, 7); x2 ^= r(x14 &+ x10, 9); x6 ^= r(x2 &+ x14, 13); x10 ^= r(x6 &+ x2, 18)
            x3 ^= r(x15 &+ x11, 7); x7 ^= r(x3 &+ x15, 9); x11 ^= r(x7 &+ x3, 13); x15 ^= r(x11 &+ x7, 18)
            x1 ^= r(x0 &+ x3, 7); x2 ^= r(x1 &+ x0, 9); x3 ^= r(x2 &+ x1, 13); x0 ^= r(x3 &+ x2, 18)
            x6 ^= r(x5 &+ x4, 7); x7 ^= r(x6 &+ x5, 9); x4 ^= r(x7 &+ x6, 13); x5 ^= r(x4 &+ x7, 18)
            x11 ^= r(x10 &+ x9, 7); x8 ^= r(x11 &+ x10, 9); x9 ^= r(x8 &+ x11, 13); x10 ^= r(x9 &+ x8, 18)
            x12 ^= r(x15 &+ x14, 7); x13 ^= r(x12 &+ x15, 9); x14 ^= r(x13 &+ x12, 13); x15 ^= r(x14 &+ x13, 18)
        }
        b[0] &+= x0; b[1] &+= x1; b[2] &+= x2; b[3] &+= x3; b[4] &+= x4; b[5] &+= x5; b[6] &+= x6; b[7] &+= x7
        b[8] &+= x8; b[9] &+= x9; b[10] &+= x10; b[11] &+= x11; b[12] &+= x12; b[13] &+= x13; b[14] &+= x14; b[15] &+= x15
    }
}

extension Data {
    init?(hex: String) {
        let c = Array(hex.utf8)
        guard c.count % 2 == 0 else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(c.count / 2)
        for i in stride(from: 0, to: c.count, by: 2) {
            guard let v = UInt8(String(decoding: c[i...(i + 1)], as: UTF8.self), radix: 16) else { return nil }
            out.append(v)
        }
        self.init(out)
    }
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

public enum AccountError: LocalizedError, Equatable {
    case offline
    case invalidInput
    case wrongCredentials
    case wrongInvite
    case alreadyExists
    case tooMany
    case server(Int)

    public var errorDescription: String? {
        switch self {
        case .offline: return "No connection. Try again once you are online."
        case .invalidInput: return "Enter a valid email and a password of at least 10 characters."
        case .wrongCredentials: return "Wrong email or password."
        case .wrongInvite: return "This invitation code is not valid."
        case .alreadyExists: return "This email already has an account. Sign in instead."
        case .tooMany: return "Too many attempts. Wait a few minutes."
        case .server(let code): return "The account service couldn’t answer (code \(code))."
        }
    }
}

/// An account's subscription, as the site reads it from Stripe. Amounts in euro cents.
public struct Membership: Equatable, Sendable {
    public var status: String
    /// The lifetime benefit: the 50% discount is attached to the subscription.
    public var lifetime: Bool
    public var full: Int
    public var price: Int
    public var trialEnd: Date?
    public var periodEnd: Date?
    /// Cancelled: stays active until the end of the period.
    public var canceling: Bool
    public var since: Date?

    public init(status: String, lifetime: Bool = true, full: Int = 2599, price: Int = 1299, trialEnd: Date? = nil,
                periodEnd: Date? = nil, canceling: Bool = false, since: Date? = nil) {
        (self.status, self.lifetime, self.full, self.price) = (status, lifetime, full, price)
        (self.trialEnd, self.periodEnd, self.canceling, self.since) = (trialEnd, periodEnd, canceling, since)
    }

    public var isRunning: Bool { ["trialing", "active", "past_due", "unpaid", "paused"].contains(status) }

    public static func euros(_ cents: Int) -> String { String(format: "€%d.%02d", cents / 100, cents % 100) }

    static func parse(_ value: Any?) -> Membership? {
        guard let v = value as? [String: Any], let status = v["status"] as? String,
              let full = v["full"] as? Int, let price = v["price"] as? Int else { return nil }
        func date(_ key: String) -> Date? { (v[key] as? Double).map { Date(timeIntervalSince1970: $0) } }
        return Membership(status: status, lifetime: v["lifetime"] as? Bool ?? false, full: full, price: price,
                          trialEnd: date("trial_end"), periodEnd: date("period_end"),
                          canceling: v["canceling"] as? Bool ?? false, since: date("since"))
    }
}

public struct AccountClient: Sendable {
    public static let defaultBase = URL(string: "https://\(ServerConfig.accountHost)/sync")!
    /// Version of the terms accepted: the one the service requires.
    public static let terms = "2026-12-05"
    public static let minimumPassword = 10
    public static let maximumMessage = 4000

    public let base: URL
    private let session: URLSession

    public init(base: URL = AccountClient.defaultBase, session: URLSession = URLSession(configuration: .ephemeral)) {
        self.base = base
        self.session = session
    }

    public static func normalized(email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func isValid(email: String) -> Bool {
        normalized(email: email).range(of: #"^[^@\s]{1,64}@[^@\s]{1,180}\.[^@\s.]{2,24}$"#, options: .regularExpression) != nil
    }

    /// - Returns: the session token.
    public func signUp(email: String, password: String, invite: String, device: String) async throws -> String {
        guard Self.isValid(email: email), password.count >= Self.minimumPassword else { throw AccountError.invalidInput }
        let salt = WhaKey.newSalt()
        guard let key = WhaKey.derive(password: password, saltHex: salt) else { throw AccountError.invalidInput }
        return try await token("api/signup", ["email": Self.normalized(email: email), "auth": key.auth, "salt": salt,
                                             "accept": Self.terms, "invite": invite.trimmingCharacters(in: .whitespacesAndNewlines),
                                             "device": device])
    }

    public func signIn(email: String, password: String, device: String) async throws -> String {
        guard Self.isValid(email: email), !password.isEmpty else { throw AccountError.invalidInput }
        let email = Self.normalized(email: email)
        var parts = URLComponents(url: base.appendingPathComponent("api/salt"), resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "email", value: email)]
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        let reply = try await send(URLRequest(url: parts.url!))
        guard let salt = reply["salt"] as? String, let key = WhaKey.derive(password: password, saltHex: salt)
        else { throw AccountError.server(200) }
        return try await token("api/login", ["email": email, "auth": key.auth, "device": device])
    }

    public func email(token: String) async throws -> String {
        let reply = try await send(request("api/me", method: "GET", token: token))
        guard let email = reply["email"] as? String else { throw AccountError.server(200) }
        return email
    }

    /// Does this account open the developer menu? The server says so.
    public func isDeveloper(token: String) async throws -> Bool {
        let reply = try await send(request("api/me", method: "GET", token: token))
        return reply["developer"] as? Bool ?? false
    }

    /// "Contact us": saved on the server. An expired token does not prevent writing: the message then leaves without an account.
    public func contact(message: String, email: String, token: String?, device: String, app: String) async throws {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.unicodeScalars.count <= Self.maximumMessage else { throw AccountError.invalidInput }
        var body = ["message": text, "device": device, "app": app]
        if Self.isValid(email: email) { body["email"] = Self.normalized(email: email) }
        var r = request("api/contact", method: "POST", token: token)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        do { _ = try await send(r) }
        catch AccountError.wrongCredentials where token != nil {
            r.setValue(nil, forHTTPHeaderField: "Authorization")
            _ = try await send(r)
        }
    }

    /// Asks the service to send the install link to the account's address.
    public func emailDownloadLink(token: String) async throws {
        var r = request("api/email-link", method: "POST", token: token)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data("{}".utf8)
        _ = try await send(r)
    }

    /// nil: no subscription on this account.
    public func membership(token: String) async throws -> Membership? {
        try membership(in: await send(request("api/billing", method: "GET", token: token)))
    }

    /// Cancels at the end of the period, or reverses the cancellation.
    public func setMembership(canceled: Bool, token: String) async throws -> Membership? {
        var r = request(canceled ? "api/billing/cancel" : "api/billing/resume", method: "POST", token: token)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data("{}".utf8)
        return try membership(in: await send(r))
    }

    private func membership(in reply: [String: Any]) throws -> Membership? {
        if reply["subscription"] is NSNull { return nil }
        guard let found = Membership.parse(reply["subscription"]) else { throw AccountError.server(200) }
        return found
    }

    public func signOut(token: String) async throws {
        var r = request("api/logout", method: "POST", token: token)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data("{}".utf8)
        _ = try await send(r)
    }

    public func deleteAccount(token: String) async throws {
        _ = try await send(request("api/account", method: "DELETE", token: token))
    }

    private func request(_ path: String, method: String, token: String? = nil) -> URLRequest {
        var r = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 30)
        r.httpMethod = method
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return r
    }

    private func token(_ path: String, _ body: [String: String]) async throws -> String {
        var r = request(path, method: "POST")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let reply = try await send(r)
        guard let token = reply["token"] as? String, !token.isEmpty else { throw AccountError.server(200) }
        return token
    }

    private func send(_ request: URLRequest) async throws -> [String: Any] {
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch { throw AccountError.offline }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        switch status {
        case 200: if let reply { return reply }
        case 400: throw AccountError.invalidInput
        case 401: throw AccountError.wrongCredentials
        case 403: throw AccountError.wrongInvite
        case 409: throw AccountError.alreadyExists
        case 429: throw AccountError.tooMany
        default: break
        }
        throw AccountError.server(status)
    }
}
