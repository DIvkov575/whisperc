import CryptoKit
import Foundation

struct DictateFormatResult: Sendable {
    let output: String
    let model: String
    let latencyMs: Double
}

struct SessionState: Sendable {
    let sessionID: String
    let sessionToken: String
    let sessionKey: Data
    let expiresAt: TimeInterval
    let model: String
}

enum AuthError: Error, LocalizedError {
    case missingCredentials
    case badServerResponse(Int, String)
    case serverProofMismatch
    case invalidPayload(String)

    var errorDescription: String? {
        switch self {
        case .missingCredentials: return "Not enrolled. Run: CppDictate --enroll <url> <device_id> <secret_hex>"
        case .badServerResponse(let code, let body): return "HTTP \(code): \(body)"
        case .serverProofMismatch: return "Mutual auth failed: server proof mismatch (possible MITM or wrong secret)"
        case .invalidPayload(let msg): return "Invalid payload: \(msg)"
        }
    }
}

actor DictateAuthClient {
    private let creds: Credentials
    private var session: SessionState?
    private let urlSession: URLSession

    init(creds: Credentials) {
        self.creds = creds
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        self.urlSession = URLSession(configuration: cfg)
    }

    private static func randomHex(bytes: Int) -> String {
        var data = Data(count: bytes)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        return data.hexString
    }

    private static func hmacData(key: Data, message: String) -> Data {
        let sym = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: sym)
        return Data(mac)
    }

    private static func hmacHex(key: Data, message: String) -> String {
        hmacData(key: key, message: message).hexString
    }

    private static func sha256Hex(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).hexString
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    private func postJSON(path: String, body: [String: Any], headers: [String: String] = [:]) async throws -> (Int, Data) {
        let url = creds.endpoint.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await urlSession.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (code, data)
    }

    func handshake() async throws -> SessionState {
        let clientNonce = Self.randomHex(bytes: 24)
        let hsBody: [String: Any] = [
            "device_id": creds.deviceID,
            "client_nonce": clientNonce,
            "protocol_version": 1,
            "capabilities": ["cpp-format", "raw", "feedback"],
        ]
        let (hsCode, hsData) = try await postJSON(path: "/v1/handshake", body: hsBody)
        guard hsCode == 200 else {
            throw AuthError.badServerResponse(hsCode, String(data: hsData, encoding: .utf8) ?? "")
        }
        guard
            let hs = try JSONSerialization.jsonObject(with: hsData) as? [String: Any],
            let challengeID = hs["challenge_id"] as? String,
            let serverNonce = hs["server_nonce"] as? String,
            let serverTime = hs["server_time"] as? Int,
            let serverProof = hs["server_proof"] as? String
        else {
            throw AuthError.invalidPayload("handshake response")
        }

        // Verify server holds device_secret (mutual authentication)
        let expectedServerProof = Self.hmacHex(
            key: creds.secret,
            message: "server|v1|\(creds.deviceID)|\(clientNonce)|\(serverNonce)|\(serverTime)|\(challengeID)"
        )
        guard Self.constantTimeEqual(expectedServerProof, serverProof.lowercased()) else {
            throw AuthError.serverProofMismatch
        }

        let clientProof = Self.hmacHex(
            key: creds.secret,
            message: "client|v1|\(creds.deviceID)|\(clientNonce)|\(serverNonce)|\(serverTime)|\(challengeID)"
        )
        let authBody: [String: Any] = [
            "challenge_id": challengeID,
            "device_id": creds.deviceID,
            "client_proof": clientProof,
        ]
        let (authCode, authData) = try await postJSON(path: "/v1/auth", body: authBody)
        guard authCode == 200 else {
            throw AuthError.badServerResponse(authCode, String(data: authData, encoding: .utf8) ?? "")
        }
        guard
            let auth = try JSONSerialization.jsonObject(with: authData) as? [String: Any],
            let sessionID = auth["session_id"] as? String,
            let sessionToken = auth["session_token"] as? String,
            let expiresAt = auth["expires_at"] as? Double
        else {
            throw AuthError.invalidPayload("auth response")
        }
        let model = (auth["model"] as? String) ?? "cpp-dictate"
        let sessionKey = Self.hmacData(
            key: creds.secret,
            message: "session|v1|\(sessionID)|\(creds.deviceID)|\(clientNonce)|\(serverNonce)"
        )
        let state = SessionState(
            sessionID: sessionID,
            sessionToken: sessionToken,
            sessionKey: sessionKey,
            expiresAt: expiresAt,
            model: model
        )
        self.session = state
        return state
    }

    private func ensureSession() async throws -> SessionState {
        if let s = session, s.expiresAt - Date().timeIntervalSince1970 > 60 {
            return s
        }
        return try await handshake()
    }

    private func signedPost(path: String, bodyDict: [String: Any], retry: Bool = true) async throws -> (Int, Data) {
        let sess = try await ensureSession()
        let raw = try JSONSerialization.data(withJSONObject: bodyDict)
        let ts = String(Int(Date().timeIntervalSince1970))
        let nonce = Self.randomHex(bytes: 16)
        let canonical = "POST|\(path)|\(ts)|\(nonce)|\(Self.sha256Hex(raw))"
        let sig = Self.hmacHex(key: sess.sessionKey, message: canonical)

        let url = creds.endpoint.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(sess.sessionToken)", forHTTPHeaderField: "Authorization")
        req.setValue(ts, forHTTPHeaderField: "X-Dictate-Timestamp")
        req.setValue(nonce, forHTTPHeaderField: "X-Dictate-Nonce")
        req.setValue(sig, forHTTPHeaderField: "X-Dictate-Signature")
        req.httpBody = raw

        let (data, resp) = try await urlSession.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 && retry {
            self.session = nil
            return try await signedPost(path: path, bodyDict: bodyDict, retry: false)
        }
        return (code, data)
    }

    func format(text: String, mode: String = "cpp") async throws -> DictateFormatResult {
        let (code, data) = try await signedPost(path: "/v1/format", bodyDict: ["text": text, "mode": mode])
        guard code == 200 else {
            throw AuthError.badServerResponse(code, String(data: data, encoding: .utf8) ?? "")
        }
        guard
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let output = obj["output"] as? String
        else {
            throw AuthError.invalidPayload("format response")
        }
        let model = (obj["model"] as? String) ?? "cpp-dictate"
        let ms = (obj["latency_ms"] as? Double) ?? 0
        return DictateFormatResult(output: output, model: model, latencyMs: ms)
    }

    func checkHealth() async throws -> Bool {
        let url = creds.endpoint.appendingPathComponent("healthz")
        let (data, resp) = try await urlSession.data(from: url)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (obj?["ok"] as? Bool) ?? false
    }
}
