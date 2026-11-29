import Foundation
import CryptoKit
import BigInt

/// SRP-6a (3072 Bit, SHA-512) für die HomeKit-Kopplung (Pair Setup), Benutzer „Pair-Setup“.
/// Alle Werte werden wie in der HAP-Spezifikation auf feste Länge aufgefüllt (A, B, S: 384 Byte).
final class SRPServer {
    static let length = 384
    static let N = BigUInt("""
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD\
        EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED\
        EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F\
        83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B\
        E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510\
        15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7\
        ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200C\
        BBE117577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF
        """, radix: 16)!
    static let g = BigUInt(5)

    let salt: Data
    let publicKey: Data          // B (384 Byte)
    private(set) var sessionKey: Data?   // K = H(S), 64 Byte

    private let username = "Pair-Setup"
    private let verifier: BigUInt
    private let b: BigUInt
    private let B: BigUInt

    init(setupCode: String) {
        var saltBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes)
        salt = Data(saltBytes)

        let inner = Self.hash(Data("\(username):\(setupCode)".utf8))
        let x = BigUInt(Self.hash(salt + inner))
        verifier = Self.g.power(x, modulus: Self.N)

        var bBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bBytes.count, &bBytes)
        b = BigUInt(Data(bBytes))

        let k = BigUInt(Self.hash(Self.pad(Self.N) + Self.pad(Self.g)))
        B = (k * verifier + Self.g.power(b, modulus: Self.N)) % Self.N
        publicKey = Self.pad(B)
    }

    /// Prüft den Beweis M1 des iPhones. Gibt den eigenen Beweis M2 zurück oder nil bei falschem Code.
    func verify(clientPublicKey AData: Data, clientProof M1: Data) -> Data? {
        let A = BigUInt(AData)
        guard A % Self.N != 0 else { return nil }
        let Apad = Self.pad(A)

        let u = BigUInt(Self.hash(Apad + publicKey))
        guard u != 0 else { return nil }
        let S = (A * verifier.power(u, modulus: Self.N) % Self.N).power(b, modulus: Self.N)
        let K = Self.hash(Self.pad(S))

        let hN = Self.hash(Self.N.serialize())
        let hG = Self.hash(Self.g.serialize())
        let hGroup = Data(zip(hN, hG).map { $0 ^ $1 })
        let expected = Self.hash(hGroup + Self.hash(Data(username.utf8)) + salt + Apad + publicKey + K)
        guard expected == M1 else { return nil }

        sessionKey = K
        return Self.hash(Apad + M1 + K)
    }

    static func hash(_ data: Data) -> Data { Data(SHA512.hash(data: data)) }

    static func pad(_ value: BigUInt) -> Data {
        let raw = value.serialize()
        return raw.count >= length ? raw : Data(repeating: 0, count: length - raw.count) + raw
    }
}

/// Hilfsfunktionen für die HAP-Kryptografie.
enum HAPCrypto {
    static func hkdf(_ input: Data, salt: String, info: String) -> SymmetricKey {
        HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: input),
                               salt: Data(salt.utf8), info: Data(info.utf8), outputByteCount: 32)
    }

    static func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

    /// Nonce: 4 Null-Bytes + 8 Byte (Text wie „PS-Msg05“ oder Zähler little-endian).
    static func nonce(_ label: String) -> Data { Data(repeating: 0, count: 4) + Data(label.utf8) }
    static func nonce(_ counter: UInt64) -> Data {
        var c = counter.littleEndian
        return Data(repeating: 0, count: 4) + withUnsafeBytes(of: &c) { Data($0) }
    }

    static func seal(_ plain: Data, key: SymmetricKey, nonce: Data, aad: Data = Data()) throws -> Data {
        let box = try ChaChaPoly.seal(plain, using: key, nonce: ChaChaPoly.Nonce(data: nonce), authenticating: aad)
        return box.ciphertext + box.tag
    }

    static func open(_ sealed: Data, key: SymmetricKey, nonce: Data, aad: Data = Data()) throws -> Data {
        guard sealed.count >= 16 else { throw CryptoKitError.incorrectParameterSize }
        let box = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: nonce),
                                           ciphertext: Data(sealed.prefix(sealed.count - 16)),
                                           tag: Data(sealed.suffix(16)))
        return try ChaChaPoly.open(box, using: key, authenticating: aad)
    }
}
