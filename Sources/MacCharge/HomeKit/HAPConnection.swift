import Foundation
import Network
import CryptoKit

struct HAPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    var query: [String: String] {
        guard let q = path.split(separator: "?", maxSplits: 1).dropFirst().first else { return [:] }
        var result: [String: String] = [:]
        for pair in q.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            let key = String(kv[0])
            let value = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
            result[key] = value
        }
        return result
    }
}

enum HAPResponse {
    case tlv(Data)
    case json(Int, Any)
    case empty(Int)

    func serialize() -> Data {
        let status: Int
        var contentType: String?
        let body: Data
        switch self {
        case .tlv(let data): status = 200; contentType = "application/pairing+tlv8"; body = data
        case .json(let code, let object): status = code; contentType = "application/hap+json"; body = HAPServer.json(object)
        case .empty(let code): status = code; body = Data()
        }
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        if let contentType { head += "Content-Type: \(contentType)\r\n" }
        head += "Content-Length: \(body.count)\r\n\r\n"
        return Data(head.utf8) + body
    }

    private static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 204: return "No Content"
        case 207: return "Multi-Status"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 470: return "Connection Authorization Required"
        default: return "Error"
        }
    }
}

/// Eine TCP-Verbindung eines HomeKit-Geräts (iPhone, Mac, Home-Steuerzentrale).
final class HAPConnection {
    struct VerifyContext {
        let sharedSecret: Data
        let iosPublic: Data
        let accessoryPublic: Data
        let encryptKey: SymmetricKey
    }

    var onClose: (() -> Void)?
    var srp: SRPServer?
    var verifyContext: VerifyContext?
    /// Wird nach dem Senden von Pair-Verify M4 aktiv.
    var pendingSession: (read: SymmetricKey, write: SymmetricKey, controllerID: String, admin: Bool)?

    private(set) var controllerID: String?
    private(set) var isAdmin = false
    var isVerified: Bool { writeKey != nil }

    private let connection: NWConnection
    private weak var server: HAPServer?
    private let queue: DispatchQueue
    private var raw = Data()
    private var plain = Data()
    private var readKey: SymmetricKey?
    private var writeKey: SymmetricKey?
    private var readCounter: UInt64 = 0
    private var writeCounter: UInt64 = 0
    private var subscriptions = Set<Int>()
    private var closed = false

    init(connection: NWConnection, server: HAPServer, queue: DispatchQueue) {
        self.connection = connection
        self.server = server
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func close() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClose?()
    }

    func isSubscribed(_ iid: Int) -> Bool { subscriptions.contains(iid) }
    func setSubscribed(_ iid: Int, _ on: Bool) {
        if on { subscriptions.insert(iid) } else { subscriptions.remove(iid) }
    }

    // MARK: Empfangen

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.process(data) }
            if complete || error != nil { self.close() } else if !self.closed { self.receive() }
        }
    }

    private func process(_ data: Data) {
        if let key = readKey {
            raw.append(data)
            // Rahmen: 2 Byte Länge (LE) | verschlüsselte Daten | 16 Byte Tag
            while raw.count >= 2 {
                let bytes = [UInt8](raw.prefix(2))
                let length = Int(bytes[0]) | (Int(bytes[1]) << 8)
                guard raw.count >= 2 + length + 16 else { break }
                let aad = Data(raw.prefix(2))
                let sealed = Data(raw.dropFirst(2).prefix(length + 16))
                raw = Data(raw.dropFirst(2 + length + 16))
                do {
                    plain.append(try HAPCrypto.open(sealed, key: key, nonce: HAPCrypto.nonce(readCounter), aad: aad))
                    readCounter += 1
                } catch {
                    Log.info("HomeKit: Entschlüsselung fehlgeschlagen – Verbindung getrennt")
                    close()
                    return
                }
            }
        } else {
            plain.append(data)
        }
        while let request = nextRequest() {
            guard let server else { return }
            let response = server.handle(request, from: self)
            send(response.serialize())
            if let session = pendingSession {
                pendingSession = nil
                readKey = session.read
                writeKey = session.write
                controllerID = session.controllerID
                isAdmin = session.admin
                server.sessionEstablished(self)
            }
        }
    }

    /// Zerlegt den Klartext-Puffer in HTTP-Anfragen (Header + Content-Length-Body).
    private func nextRequest() -> HAPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let range = plain.range(of: separator) else { return nil }
        guard let head = String(data: plain[plain.startIndex..<range.lowerBound], encoding: .utf8) else {
            plain.removeAll(); return nil
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { plain.removeAll(); return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = range.upperBound
        guard plain.distance(from: bodyStart, to: plain.endIndex) >= length else { return nil }
        let bodyEnd = plain.index(bodyStart, offsetBy: length)
        let body = Data(plain[bodyStart..<bodyEnd])
        plain = Data(plain[bodyEnd...])
        return HAPRequest(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: body)
    }

    // MARK: Senden

    func sendEvent(_ body: Data, completion: @escaping () -> Void) {
        let head = "EVENT/1.0 200 OK\r\nContent-Type: application/hap+json\r\nContent-Length: \(body.count)\r\n\r\n"
        send(Data(head.utf8) + body, completion: completion)
    }

    private func send(_ data: Data, completion: (() -> Void)? = nil) {
        guard !closed else { completion?(); return }
        var payload = data
        if let key = writeKey {
            var framed = Data()
            var offset = 0
            let bytes = [UInt8](data)
            while offset < bytes.count {
                let chunk = Data(bytes[offset..<min(offset + 1024, bytes.count)])
                let aad = Data([UInt8(chunk.count & 0xFF), UInt8(chunk.count >> 8)])
                guard let sealed = try? HAPCrypto.seal(chunk, key: key, nonce: HAPCrypto.nonce(writeCounter), aad: aad) else {
                    completion?(); return
                }
                writeCounter += 1
                framed.append(aad)
                framed.append(sealed)
                offset += chunk.count
            }
            payload = framed
        }
        connection.send(content: payload, completion: .contentProcessed { _ in completion?() })
    }
}
