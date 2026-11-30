import Foundation
import CryptoKit

/// Dauerhafte HomeKit-Identität von MacCharge: Geräte-ID, Langzeitschlüssel, Setup-Code und Kopplungen.
/// Gespeichert in ~/Library/Application Support/MacCharge/homekit.json (nur für den Benutzer lesbar).
struct HAPIdentity: Codable {
    struct Pairing: Codable, Equatable {
        var id: String
        var publicKey: Data
        var admin: Bool
    }

    var deviceID: String          // z. B. "3A:9F:12:C4:7B:E0"
    var privateKey: Data          // Ed25519 (raw, 32 Byte)
    var setupCode: String         // "XXX-XX-XXX"
    var setupID: String           // 4 Zeichen für den QR-Code
    var pairings: [Pairing]
    var configNumber: Int
    /// Einmal gewählter TCP-Port – bleibt auch nach Neustarts gleich, damit HomeKit-Geräte sofort wiederfinden.
    var port: UInt16? = nil

    var signingKey: Curve25519.Signing.PrivateKey {
        (try? Curve25519.Signing.PrivateKey(rawRepresentation: privateKey)) ?? Curve25519.Signing.PrivateKey()
    }

    var isPaired: Bool { !pairings.isEmpty }

    static func generate(setupCode fixedCode: String? = nil) -> HAPIdentity {
        var mac = [UInt8](repeating: 0, count: 6)
        _ = SecRandomCopyBytes(kSecRandomDefault, mac.count, &mac)
        let id = mac.map { String(format: "%02X", $0) }.joined(separator: ":")
        let chars = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        let setupID = String((0..<4).map { _ in chars[Int.random(in: 0..<chars.count)] })
        return HAPIdentity(deviceID: id,
                           privateKey: Curve25519.Signing.PrivateKey().rawRepresentation,
                           setupCode: fixedCode ?? randomSetupCode(),
                           setupID: setupID,
                           pairings: [],
                           configNumber: 1)
    }

    /// Zufälliger Setup-Code ohne die von Apple verbotenen trivialen Codes.
    static func randomSetupCode() -> String {
        let invalid: Set<String> = ["00000000", "11111111", "22222222", "33333333", "44444444", "55555555",
                                    "66666666", "77777777", "88888888", "99999999", "12345678", "87654321"]
        var digits: String
        repeat {
            digits = String((0..<8).map { _ in Character(String(Int.random(in: 0...9))) })
        } while invalid.contains(digits)
        let d = Array(digits)
        return "\(String(d[0..<3]))-\(String(d[3..<5]))-\(String(d[5..<8]))"
    }

    // MARK: Speicher

    /// Pro Benutzer (alt) bzw. gemeinsam für alle Benutzer dieses Macs.
    static let userURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MacCharge/homekit.json")
    static let sharedURL = URL(fileURLWithPath: "/Users/Shared/MacCharge/homekit.json")

    static var testOverride: URL? {
        ProcessInfo.processInfo.environment["MACCHARGE_HAP_STORE"].map { URL(fileURLWithPath: $0) }
    }

    static var isShared: Bool {
        testOverride == nil && (UserDefaults.standard.object(forKey: "homeKitShared") as? Bool ?? true)
    }

    static var fileURL: URL { testOverride ?? (isShared ? sharedURL : userURL) }

    private static func read(_ url: URL) -> HAPIdentity? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HAPIdentity.self, from: data)
    }

    /// Lädt die Identität. Im gemeinsamen Modus wird eine bereits gekoppelte Identität eines
    /// Benutzers übernommen, falls die gemeinsame noch nicht gekoppelt ist – so muss nur einmal gekoppelt werden.
    static func load() -> HAPIdentity? {
        guard isShared else { return read(fileURL) }
        let shared = read(sharedURL)
        let user = read(userURL)
        if let user, user.isPaired, !(shared?.isPaired ?? false) {
            Log.info("HomeKit: Bestehende Kopplung für alle Benutzer übernommen")
            user.save()
            return user
        }
        if let shared { return shared }
        if let user { user.save(); return user }
        return nil
    }

    func save() {
        do {
            let url = Self.fileURL
            let fm = FileManager.default
            let shared = url == Self.sharedURL
            let dir = url.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                // Gemeinsamer Ordner muss für alle Benutzer beschreibbar sein
                if shared { try? fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: dir.path) }
            }
            try JSONEncoder().encode(self).write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: shared ? 0o666 : 0o600], ofItemAtPath: url.path)
        } catch {
            Log.info("HomeKit: Identität konnte nicht gespeichert werden: \(error.localizedDescription)")
        }
    }

    // MARK: Einrichtung

    /// Kategorie 10 = Sensor.
    static let category = 10

    /// Inhalt des HomeKit-QR-Codes („X-HM://…“).
    var setupURI: String {
        let code = UInt64(setupCode.replacingOccurrences(of: "-", with: "")) ?? 0
        // Bits: Version(3)=0 | Reserviert(4)=0 | Kategorie(8) | Flags(4: 2 = IP) | Setup-Code(27)
        let value = (UInt64(Self.category) << 31) | (UInt64(1) << 28) | code
        var encoded = String(value, radix: 36).uppercased()
        while encoded.count < 9 { encoded = "0" + encoded }
        return "X-HM://\(encoded)\(setupID)"
    }

    /// „sh“ im Bonjour-Eintrag: Base64 der ersten 4 Byte von SHA-512(setupID + deviceID).
    var setupHash: String {
        Data(SHA512.hash(data: Data((setupID + deviceID).utf8)).prefix(4)).base64EncodedString()
    }
}
