import Foundation

/// TLV8-Kodierung des HomeKit Accessory Protocol (Typ, Länge ≤ 255, Wert; längere Werte fragmentiert).
enum TLV8 {
    enum Kind: UInt8 {
        case method = 0, identifier = 1, salt = 2, publicKey = 3, proof = 4, encryptedData = 5
        case state = 6, error = 7, retryDelay = 8, certificate = 9, signature = 10, permissions = 11
        case fragmentData = 12, fragmentLast = 13, flags = 19, separator = 0xFF
    }

    enum ErrorCode: UInt8 {
        case unknown = 1, authentication = 2, backoff = 3, maxPeers = 4, maxTries = 5, unavailable = 6, busy = 7
    }

    static func encode(_ items: [(Kind, Data)]) -> Data {
        var out = Data()
        for (kind, value) in items {
            if value.isEmpty {
                out.append(kind.rawValue); out.append(0)
                continue
            }
            var offset = 0
            let bytes = [UInt8](value)
            while offset < bytes.count {
                let chunk = min(255, bytes.count - offset)
                out.append(kind.rawValue)
                out.append(UInt8(chunk))
                out.append(contentsOf: bytes[offset..<offset + chunk])
                offset += chunk
            }
        }
        return out
    }

    static func byte(_ value: UInt8) -> Data { Data([value]) }

    /// Dekodiert zu einem Wörterbuch; aufeinanderfolgende Fragmente desselben Typs werden zusammengefügt.
    static func decode(_ data: Data) -> [UInt8: Data] {
        var result: [UInt8: Data] = [:]
        let bytes = [UInt8](data)
        var i = 0
        var lastType: UInt8?
        while i + 2 <= bytes.count {
            let type = bytes[i]
            let length = Int(bytes[i + 1])
            guard i + 2 + length <= bytes.count else { break }
            let value = Data(bytes[(i + 2)..<(i + 2 + length)])
            if lastType == type, let existing = result[type] {
                result[type] = existing + value
            } else {
                result[type] = value
            }
            lastType = type
            i += 2 + length
        }
        return result
    }
}

extension Dictionary where Key == UInt8, Value == Data {
    subscript(_ kind: TLV8.Kind) -> Data? { self[kind.rawValue] }
    func byte(_ kind: TLV8.Kind) -> UInt8? { self[kind.rawValue]?.first }
}
