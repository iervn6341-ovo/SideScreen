import CryptoKit
import Foundation
import SRP
import Network

public enum CodePairingError: String, Error, LocalizedError {
    case invalidCode, unavailable, expired, locked, rejected, invalidMessage, network, cancelled
    public var errorDescription: String? {
        switch self {
        case .invalidCode: return "Enter the six digits shown on the Mac."
        case .unavailable: return "Generate a pairing code in the Mac's Wireless settings first."
        case .expired: return "The code expired. Generate a new code on the Mac."
        case .locked: return "Too many attempts. Generate a new code on the Mac."
        case .rejected: return "The code did not match, or was already used. Try again with a new Mac code."
        case .network: return "Could not reach the Mac. Check the network and try again."
        case .cancelled: return "Pairing was cancelled."
        case .invalidMessage: return "The pairing response could not be verified. Search for the Mac again."
        }
    }
}

public enum CodePairing {
    public static let identity = "SideScreen-CodePairing-v1"
    public static let configuration = SRPConfiguration<SHA256>(.N2048)
    public static func validCode(_ code: String) -> Bool {
        code.utf8.count == 6 && code.utf8.allSatisfy { (48...57).contains($0) }
    }
    public static func random(_ count: Int) -> Data {
        SymmetricKey(size: .init(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }
    public static func pairingID(_ token: Data) -> String { hex(Data(SHA256.hash(data: token).prefix(16))) }
    public static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    public static func bytes(_ text: String?, count: Int) throws -> Data {
        guard let text, text.utf8.count == count * 2, text.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { throw CodePairingError.invalidMessage }
        var data = Data(); var index = text.startIndex
        while index < text.endIndex {
            let end = text.index(index, offsetBy: 2)
            guard let value = UInt8(text[index..<end], radix: 16) else { throw CodePairingError.invalidMessage }
            data.append(value); index = end
        }
        return data
    }
    static func publicKey(_ text: String?) throws -> SRPKey {
        let data = try bytes(text, count: 256)
        let key = SRPKey(data)
        guard key.number > 0, key.number < configuration.N else { throw CodePairingError.invalidMessage }
        return key
    }
    static func transcript(port: UInt16, pair: String, salt: Data, a: Data, b: Data, cn: Data, sn: Data) throws -> Data {
        var data = Data(identity.utf8)
        data.append(UInt8(port >> 8)); data.append(UInt8(port & 255))
        data += try bytes(pair, count: 16)
        data += salt + a + b + cn + sn
        return Data(SHA256.hash(data: data))
    }
    static func key(_ secret: SRPKey, transcript: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret.bytes), salt: transcript,
                              info: Data("SideScreen-code-key".utf8), outputByteCount: 32)
    }
    static func proof(_ key: SymmetricKey, _ role: String, _ transcript: Data, _ clientProof: Data = Data()) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(role.utf8) + transcript + clientProof, using: key))
    }
    public static func equal(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
    public static func encode(_ value: [String: String]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }
    public static func decode(_ data: Data) throws -> [String: String] {
        guard data.count <= 4096, let value = try JSONSerialization.jsonObject(with: data) as? [String: String],
              value["v"] == "1" else { throw CodePairingError.invalidMessage }
        if let error = value["error"] { throw CodePairingError(rawValue: error) ?? .invalidMessage }
        return value
    }
}

/// Random, short-lived password verifier; never persisted or advertised.
public final class CodeVerifier {
    private let salt: Data
    private let verifier: SRPKey
    public init(code: String) throws {
        guard CodePairing.validCode(code) else { throw CodePairingError.invalidCode }
        let values = SRPClient(configuration: CodePairing.configuration)
            .generateSaltAndVerifier(username: CodePairing.identity, password: code)
        salt = Data(values.salt); verifier = values.verifier
    }
    public func challenge(_ hello: [String: String], port: UInt16, pair: String) throws -> CodeChallenge {
        guard hello["v"] == "1", hello["port"] == String(port), hello["pair"] == pair else {
            throw CodePairingError.invalidMessage
        }
        let a = try CodePairing.publicKey(hello["A"])
        let cn = try CodePairing.bytes(hello["nonce"], count: 16)
        let server = SRPServer(configuration: CodePairing.configuration)
        let keys = server.generateKeys(verifier: verifier)
        let secret = try server.calculateSharedSecret(clientPublicKey: a, serverKeys: keys, verifier: verifier)
        let sn = CodePairing.random(16)
        let transcript = try CodePairing.transcript(port: port, pair: pair, salt: salt,
            a: Data(a.bytes), b: Data(keys.public.bytes), cn: cn, sn: sn)
        return CodeChallenge(key: CodePairing.key(secret, transcript: transcript), transcript: transcript,
            response: ["v": "1", "s": CodePairing.hex(salt), "B": keys.public.hex,
                       "nonce": CodePairing.hex(sn), "port": String(port), "pair": pair])
    }
}

public struct CodePairingGrant {
    public let token: Data
    public let host: String
    public let port: UInt16
    public let name: String
}

public final class CodeChallenge {
    private let key: SymmetricKey
    private let transcript: Data
    public let response: [String: String]
    init(key: SymmetricKey, transcript: Data, response: [String: String]) {
        self.key = key; self.transcript = transcript; self.response = response
    }
    public func verify(_ message: [String: String]) throws -> Data {
        let proof = try CodePairing.bytes(message["proof"], count: 32)
        guard CodePairing.equal(proof, CodePairing.proof(key, "client", transcript)) else { throw CodePairingError.rejected }
        return proof
    }
    public func grant(token: Data, host: String, port: UInt16, name: String, clientProof: Data) throws -> [String: String] {
        let payload = try CodePairing.encode(["v": "1", "token": CodePairing.hex(token), "host": host, "port": String(port), "name": name])
        let box = try AES.GCM.seal(payload, using: key, authenticating: transcript)
        return ["v": "1", "proof": CodePairing.hex(CodePairing.proof(key, "server", transcript, clientProof)),
                "box": box.combined!.base64EncodedString()]
    }
}

public final class CodePairingAttempt {
    public let hello: [String: String]
    private let code: String
    private let port: UInt16
    private let pair: String
    private let keys: SRPKeyPair
    private let cn: Data
    private var key: SymmetricKey?
    private var transcript = Data()
    private var clientProof = Data()
    public init(code: String, port: UInt16, pair: String) throws {
        guard CodePairing.validCode(code) else { throw CodePairingError.invalidCode }
        _ = try CodePairing.bytes(pair, count: 16)
        self.code = code; self.port = port; self.pair = pair
        keys = SRPClient(configuration: CodePairing.configuration).generateKeys()
        cn = CodePairing.random(16)
        hello = ["v": "1", "A": keys.public.hex, "nonce": CodePairing.hex(cn), "port": String(port), "pair": pair]
    }
    public func answer(_ response: [String: String]) throws -> [String: String] {
        guard response["port"] == String(port), response["pair"] == pair else { throw CodePairingError.invalidMessage }
        let salt = try CodePairing.bytes(response["s"], count: 32)
        let b = try CodePairing.publicKey(response["B"])
        let sn = try CodePairing.bytes(response["nonce"], count: 16)
        let secret = try SRPClient(configuration: CodePairing.configuration).calculateSharedSecret(
            username: CodePairing.identity, password: code, salt: Array(salt), clientKeys: keys, serverPublicKey: b)
        transcript = try CodePairing.transcript(port: port, pair: pair, salt: salt,
            a: Data(keys.public.bytes), b: Data(b.bytes), cn: cn, sn: sn)
        let key = CodePairing.key(secret, transcript: transcript); self.key = key
        clientProof = CodePairing.proof(key, "client", transcript)
        return ["v": "1", "proof": CodePairing.hex(clientProof)]
    }
    public func finish(_ response: [String: String]) throws -> CodePairingGrant {
        guard let key, let encoded = response["box"], let data = Data(base64Encoded: encoded),
              CodePairing.equal(try CodePairing.bytes(response["proof"], count: 32),
                                CodePairing.proof(key, "server", transcript, clientProof)) else { throw CodePairingError.rejected }
        let box = try AES.GCM.SealedBox(combined: data)
        let payload = try CodePairing.decode(AES.GCM.open(box, using: key, authenticating: transcript))
        let token = try CodePairing.bytes(payload["token"], count: 32)
        guard CodePairing.pairingID(token) == pair, payload["port"] == String(port), let name = payload["name"],
              let host = payload["host"], IPv4Address(host) != nil || IPv6Address(host) != nil,
              !name.isEmpty, name.utf8.count <= 256 else { throw CodePairingError.invalidMessage }
        return CodePairingGrant(token: token, host: host, port: port, name: name)
    }
}

/// Accessed by the server's serial queue. A reserved attempt is spent even if
/// its peer disconnects, preventing unlimited concurrent/offline guesses.
public final class PairingCodeGate {
    public private(set) var code: String?
    public private(set) var expiresAt: Date?
    public private(set) var remaining = 0
    private var deadline = 0.0
    private var generation = UUID()
    private var consumed = false
    private let now: () -> TimeInterval
    public init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }
    public func generate(code: String? = nil) -> String {
        self.code = code ?? String(format: "%06u", UInt32.random(in: 0..<1_000_000))
        expiresAt = Date().addingTimeInterval(120); deadline = now() + 120
        remaining = 5; generation = UUID(); consumed = false
        return self.code!
    }
    public func reserve() throws -> UUID {
        guard code != nil, !consumed else { throw CodePairingError.unavailable }
        guard now() < deadline else { throw CodePairingError.expired }
        guard remaining > 0 else { throw CodePairingError.locked }
        remaining -= 1
        return generation
    }
    public func consume(_ ticket: UUID) throws {
        guard ticket == generation, !consumed, code != nil else { throw CodePairingError.rejected }
        guard now() < deadline else { throw CodePairingError.expired }
        consumed = true; code = nil; expiresAt = nil; remaining = 0
    }
    public func invalidate() { consumed = true; code = nil; expiresAt = nil; remaining = 0; generation = UUID() }
}
