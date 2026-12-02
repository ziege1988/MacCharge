import Foundation
import Network
import CryptoKit

/// Minimaler HomeKit-Zubehör-Server (HAP über IP) mit genau einem Gerät:
/// einem Belegungssensor „Mac aktiv“ (belegt = Mac aktiv, nicht belegt = Mac inaktiv).
///
/// Läuft komplett auf einer eigenen Queue. Funktionen:
/// Bonjour (_hap._tcp), Pair Setup (SRP), Pair Verify (X25519/Ed25519), verschlüsselte Sitzungen
/// (ChaCha20-Poly1305), /accessories, /characteristics (lesen, abonnieren), /pairings (hinzufügen,
/// entfernen, auflisten – nötig für Home-Steuerzentralen) und Ereignis-Benachrichtigungen.
final class HAPServer {
    static let occupancyIID = 11
    static let identifyIID = 2

    /// Wird auf der Main-Queue gemeldet, wenn sich der Kopplungszustand ändert.
    var onStateChange: ((_ paired: Bool, _ controllers: Int, _ connected: Int) -> Void)?
    /// Wird auf der Main-Queue gemeldet, ob die Bonjour-Anmeldung im Netzwerk aktiv ist.
    var onAdvertisedChange: ((Bool) -> Void)?

    private let queue = DispatchQueue(label: "maccharge.homekit")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: HAPConnection] = [:]
    private(set) var identity: HAPIdentity
    private var occupied: UInt8 = 1
    private let bonjourName: String
    private let accessoryName: String
    private let firmware: String
    private var setupInProgress: ObjectIdentifier?
    private var failedSetupAttempts = 0
    private var listenerFailures = 0

    init(identity: HAPIdentity, accessoryName: String, firmware: String) {
        self.identity = identity
        self.accessoryName = accessoryName
        self.firmware = Self.numericVersion(firmware)
        bonjourName = "MacCharge \(identity.deviceID.replacingOccurrences(of: ":", with: "").suffix(4))"
    }

    // MARK: Start / Stopp

    func start() {
        queue.async { self.startListener() }
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            self.connections.values.forEach { $0.close() }
            self.connections.removeAll()
        }
    }

    private func startListener() {
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            // Gespeicherten Port wiederverwenden (sonst einen freien wählen)
            let listener: NWListener
            if let saved = identity.port, let port = NWEndpoint.Port(rawValue: saved),
               let fixed = try? NWListener(using: parameters, on: port) {
                listener = fixed
            } else {
                listener = try NWListener(using: parameters)
            }
            listener.service = makeService()
            listener.newConnectionHandler = { [weak self] nw in self?.accept(nw) }
            listener.serviceRegistrationUpdateHandler = { [weak self] change in
                let advertised: Bool
                switch change {
                case .add: advertised = true
                case .remove: advertised = false
                @unknown default: return
                }
                Log.info("HomeKit: Bonjour-Anmeldung \(advertised ? "aktiv" : "entfernt")")
                DispatchQueue.main.async { self?.onAdvertisedChange?(advertised) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listenerFailures = 0
                    if let port = listener.port?.rawValue, self.identity.port != port {
                        self.identity.port = port
                        self.identity.save()
                    }
                    Log.info("HomeKit: Server bereit auf Port \(listener.port?.rawValue ?? 0) als „\(self.bonjourName)“ (gekoppelt: \(self.identity.isPaired))")
                    self.notifyState()
                case .failed(let error):
                    Log.info("HomeKit: Server-Fehler \(error) – Neustart in 1 s (gleicher Port)")
                    DispatchQueue.main.async { self.onAdvertisedChange?(false) }
                    listener.cancel()
                    if self.listener === listener { self.listener = nil }
                    // Port dauerhaft belegt (z. B. von einem anderen Programm)? Dann einen neuen wählen.
                    self.listenerFailures += 1
                    if self.listenerFailures >= 10 {
                        self.identity.port = nil
                        self.listenerFailures = 0
                    }
                    self.queue.asyncAfter(deadline: .now() + 1) {
                        if self.listener == nil { self.startListener() }
                    }
                default:
                    break
                }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            Log.info("HomeKit: Server konnte nicht starten: \(error.localizedDescription)")
        }
    }

    private func makeService() -> NWListener.Service {
        var txt = NWTXTRecord()
        txt["c#"] = "\(identity.configNumber)"
        txt["ff"] = "0"
        txt["id"] = identity.deviceID
        txt["md"] = "MacCharge"
        txt["pv"] = "1.1"
        txt["s#"] = "1"
        txt["sf"] = identity.isPaired ? "0" : "1"
        txt["ci"] = "\(HAPIdentity.category)"
        txt["sh"] = identity.setupHash
        return NWListener.Service(name: bonjourName, type: "_hap._tcp", domain: nil, txtRecord: txt)
    }

    private func updateAdvertisement() {
        listener?.service = makeService()
    }

    private func notifyState() {
        let paired = identity.isPaired
        let count = identity.pairings.count
        let connected = connections.values.filter { $0.isVerified }.count
        DispatchQueue.main.async { self.onStateChange?(paired, count, connected) }
    }

    private func accept(_ nw: NWConnection) {
        let connection = HAPConnection(connection: nw, server: self, queue: queue)
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.onClose = { [weak self] in
            guard let self else { return }
            let wasVerified = connection.isVerified
            self.connections[key] = nil
            if self.setupInProgress == key { self.setupInProgress = nil }
            if wasVerified {
                Log.info("HomeKit: Verbindung getrennt (\(connection.controllerID?.prefix(8) ?? "?")…) – Abonnenten: \(self.subscriberCount)")
            }
            self.notifyState()
        }
        connection.start()
    }

    // MARK: Zustand „Mac aktiv“

    /// Setzt den Sensor und benachrichtigt alle abonnierten HomeKit-Geräte.
    /// `completion` wird (auf der Main-Queue) aufgerufen, wenn alle Meldungen versendet sind (max. 3 s).
    func setOccupied(_ value: Bool, completion: (() -> Void)? = nil) {
        queue.async {
            let newValue: UInt8 = value ? 1 : 0
            guard newValue != self.occupied else {
                DispatchQueue.main.async { completion?() }
                return
            }
            self.occupied = newValue
            let body = Self.json(["characteristics": [["aid": 1, "iid": Self.occupancyIID, "value": Int(newValue)]]])
            let targets = self.connections.values.filter { $0.isVerified && $0.isSubscribed(Self.occupancyIID) }
            Log.info("HomeKit: Mac \(value ? "aktiv" : "inaktiv") → \(targets.count) Abonnent(en)")
            let group = DispatchGroup()
            for connection in targets {
                group.enter()
                connection.sendEvent(body) { group.leave() }
            }
            var finished = false
            let finish = {
                guard !finished else { return }
                finished = true
                DispatchQueue.main.async { completion?() }
            }
            group.notify(queue: self.queue, execute: finish)
            self.queue.asyncAfter(deadline: .now() + 3, execute: finish)
        }
    }

    // MARK: Anfragen (laufen auf `queue`)

    func handle(_ request: HAPRequest, from connection: HAPConnection) -> HAPResponse {
        let path = request.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.path
        switch (request.method, path) {
        case ("POST", "/pair-setup"):
            return .tlv(pairSetup(TLV8.decode(request.body), connection))
        case ("POST", "/pair-verify"):
            return .tlv(pairVerify(TLV8.decode(request.body), connection))
        case ("POST", "/identify"):
            if identity.isPaired { return .json(400, ["status": -70401]) }
            Log.info("HomeKit: Identifizieren angefordert")
            return .empty(204)
        default:
            break
        }

        guard connection.isVerified else { return .json(470, ["status": -70401]) }

        switch (request.method, path) {
        case ("GET", "/accessories"):
            return .json(200, accessoryDatabase())
        case ("GET", "/characteristics"):
            return readCharacteristics(query: request.query)
        case ("PUT", "/characteristics"):
            return writeCharacteristics(request.body, connection)
        case ("POST", "/pairings"):
            return .tlv(pairings(TLV8.decode(request.body), connection))
        default:
            return .empty(404)
        }
    }

    // MARK: Pair Setup (M1–M6)

    private func pairSetup(_ tlv: [UInt8: Data], _ connection: HAPConnection) -> Data {
        let state = tlv.byte(.state) ?? 0
        func error(_ code: TLV8.ErrorCode, _ next: UInt8) -> Data {
            TLV8.encode([(.state, TLV8.byte(next)), (.error, TLV8.byte(code.rawValue))])
        }

        switch state {
        case 1:
            if identity.isPaired { return error(.unavailable, 2) }
            if failedSetupAttempts >= 100 { return error(.maxTries, 2) }
            let key = ObjectIdentifier(connection)
            if let busy = setupInProgress, busy != key, connections[busy] != nil { return error(.busy, 2) }
            setupInProgress = key
            Log.info("HomeKit: Kopplung gestartet")
            let srp = SRPServer(setupCode: identity.setupCode)
            connection.srp = srp
            return TLV8.encode([(.state, TLV8.byte(2)), (.publicKey, srp.publicKey), (.salt, srp.salt)])

        case 3:
            guard let srp = connection.srp, let A = tlv[.publicKey], let proof = tlv[.proof] else {
                return error(.unknown, 4)
            }
            guard let serverProof = srp.verify(clientPublicKey: A, clientProof: proof) else {
                failedSetupAttempts += 1
                Log.info("HomeKit: Kopplung abgelehnt – falscher Setup-Code")
                return error(.authentication, 4)
            }
            return TLV8.encode([(.state, TLV8.byte(4)), (.proof, serverProof)])

        case 5:
            guard let K = connection.srp?.sessionKey, let encrypted = tlv[.encryptedData] else {
                return error(.unknown, 6)
            }
            let encryptKey = HAPCrypto.hkdf(K, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
            guard let plain = try? HAPCrypto.open(encrypted, key: encryptKey, nonce: HAPCrypto.nonce("PS-Msg05")) else {
                return error(.authentication, 6)
            }
            let sub = TLV8.decode(plain)
            guard let idData = sub[.identifier], let ltpk = sub[.publicKey], let signature = sub[.signature],
                  let controllerID = String(data: idData, encoding: .utf8),
                  let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: ltpk) else {
                return error(.unknown, 6)
            }
            let controllerX = HAPCrypto.bytes(HAPCrypto.hkdf(K, salt: "Pair-Setup-Controller-Sign-Salt",
                                                             info: "Pair-Setup-Controller-Sign-Info"))
            guard publicKey.isValidSignature(signature, for: controllerX + idData + ltpk) else {
                return error(.authentication, 6)
            }

            // Kopplung speichern (erstes Gerät ist Administrator)
            identity.pairings.removeAll { $0.id == controllerID }
            identity.pairings.append(.init(id: controllerID, publicKey: ltpk, admin: true))
            identity.save()

            let signingKey = identity.signingKey
            let accessoryLTPK = signingKey.publicKey.rawRepresentation
            let accessoryX = HAPCrypto.bytes(HAPCrypto.hkdf(K, salt: "Pair-Setup-Accessory-Sign-Salt",
                                                            info: "Pair-Setup-Accessory-Sign-Info"))
            let accessoryID = Data(identity.deviceID.utf8)
            guard let accessorySignature = try? signingKey.signature(for: accessoryX + accessoryID + accessoryLTPK),
                  let sealed = try? HAPCrypto.seal(TLV8.encode([(.identifier, accessoryID),
                                                                (.publicKey, accessoryLTPK),
                                                                (.signature, accessorySignature)]),
                                                   key: encryptKey, nonce: HAPCrypto.nonce("PS-Msg06")) else {
                return error(.unknown, 6)
            }
            connection.srp = nil
            setupInProgress = nil
            failedSetupAttempts = 0
            Log.info("HomeKit: Gekoppelt mit Gerät \(controllerID.prefix(8))…")
            updateAdvertisement()
            notifyState()
            return TLV8.encode([(.state, TLV8.byte(6)), (.encryptedData, sealed)])

        default:
            return error(.unknown, state &+ 1)
        }
    }

    // MARK: Pair Verify (M1–M4)

    private func pairVerify(_ tlv: [UInt8: Data], _ connection: HAPConnection) -> Data {
        let state = tlv.byte(.state) ?? 0
        func error(_ code: TLV8.ErrorCode, _ next: UInt8) -> Data {
            TLV8.encode([(.state, TLV8.byte(next)), (.error, TLV8.byte(code.rawValue))])
        }

        switch state {
        case 1:
            guard let iosPublic = tlv[.publicKey],
                  let iosKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: iosPublic) else {
                return error(.unknown, 2)
            }
            let sessionKey = Curve25519.KeyAgreement.PrivateKey()
            guard let shared = try? sessionKey.sharedSecretFromKeyAgreement(with: iosKey) else { return error(.unknown, 2) }
            let sharedData = shared.withUnsafeBytes { Data($0) }
            let accessoryPublic = sessionKey.publicKey.rawRepresentation
            let accessoryID = Data(identity.deviceID.utf8)
            let encryptKey = HAPCrypto.hkdf(sharedData, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
            guard let signature = try? identity.signingKey.signature(for: accessoryPublic + accessoryID + iosPublic),
                  let sealed = try? HAPCrypto.seal(TLV8.encode([(.identifier, accessoryID), (.signature, signature)]),
                                                   key: encryptKey, nonce: HAPCrypto.nonce("PV-Msg02")) else {
                return error(.unknown, 2)
            }
            connection.verifyContext = .init(sharedSecret: sharedData, iosPublic: iosPublic,
                                             accessoryPublic: accessoryPublic, encryptKey: encryptKey)
            return TLV8.encode([(.state, TLV8.byte(2)), (.publicKey, accessoryPublic), (.encryptedData, sealed)])

        case 3:
            guard let context = connection.verifyContext, let encrypted = tlv[.encryptedData],
                  let plain = try? HAPCrypto.open(encrypted, key: context.encryptKey, nonce: HAPCrypto.nonce("PV-Msg03")) else {
                return error(.authentication, 4)
            }
            let sub = TLV8.decode(plain)
            guard let idData = sub[.identifier], let signature = sub[.signature],
                  let controllerID = String(data: idData, encoding: .utf8),
                  let pairing = identity.pairings.first(where: { $0.id == controllerID }),
                  let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pairing.publicKey),
                  publicKey.isValidSignature(signature, for: context.iosPublic + idData + context.accessoryPublic) else {
                Log.info("HomeKit: Verbindung abgelehnt (unbekanntes Gerät)")
                return error(.authentication, 4)
            }
            // Sitzungsschlüssel aktivieren – gilt ab der nächsten Nachricht (Antwort M4 geht noch unverschlüsselt raus)
            connection.pendingSession = (
                read: HAPCrypto.hkdf(context.sharedSecret, salt: "Control-Salt", info: "Control-Write-Encryption-Key"),
                write: HAPCrypto.hkdf(context.sharedSecret, salt: "Control-Salt", info: "Control-Read-Encryption-Key"),
                controllerID: controllerID, admin: pairing.admin)
            connection.verifyContext = nil
            return TLV8.encode([(.state, TLV8.byte(4))])

        default:
            return error(.unknown, state &+ 1)
        }
    }

    /// Wird von der Verbindung aufgerufen, sobald die verschlüsselte Sitzung aktiv ist.
    func sessionEstablished(_ connection: HAPConnection) {
        let total = connections.values.filter { $0.isVerified }.count
        Log.info("HomeKit: Gerät verbunden (\(connection.controllerID?.prefix(8) ?? "?")…) – verbunden: \(total), Abonnenten: \(subscriberCount)")
        notifyState()
    }

    private var subscriberCount: Int {
        connections.values.filter { $0.isVerified && $0.isSubscribed(Self.occupancyIID) }.count
    }

    // MARK: Pairings (hinzufügen, entfernen, auflisten)

    private func pairings(_ tlv: [UInt8: Data], _ connection: HAPConnection) -> Data {
        func error(_ code: TLV8.ErrorCode) -> Data {
            TLV8.encode([(.state, TLV8.byte(2)), (.error, TLV8.byte(code.rawValue))])
        }
        guard connection.isAdmin else { return error(.authentication) }
        let ok = TLV8.encode([(.state, TLV8.byte(2))])

        switch tlv.byte(.method) ?? 0 {
        case 3: // hinzufügen (z. B. Home-Steuerzentrale, weitere Bewohner)
            guard let idData = tlv[.identifier], let id = String(data: idData, encoding: .utf8),
                  let key = tlv[.publicKey] else { return error(.unknown) }
            let admin = (tlv.byte(.permissions) ?? 0) == 1
            if let index = identity.pairings.firstIndex(where: { $0.id == id }) {
                guard identity.pairings[index].publicKey == key else { return error(.unknown) }
                identity.pairings[index].admin = admin
            } else {
                guard identity.pairings.count < 16 else { return error(.maxPeers) }
                identity.pairings.append(.init(id: id, publicKey: key, admin: admin))
            }
            identity.save()
            Log.info("HomeKit: Gerät hinzugefügt (\(admin ? "Admin" : "Benutzer"))")
            notifyState()
            return ok

        case 4: // entfernen
            guard let idData = tlv[.identifier], let id = String(data: idData, encoding: .utf8) else { return error(.unknown) }
            identity.pairings.removeAll { $0.id == id }
            if !identity.pairings.contains(where: { $0.admin }) {
                identity.pairings.removeAll() // ohne Administrator ist das Zubehör nicht mehr verwaltbar
            }
            identity.save()
            Log.info("HomeKit: Gerät entfernt – verbleibend: \(identity.pairings.count)")
            let remaining = Set(identity.pairings.map(\.id))
            // Verbindungen entfernter Geräte nach der Antwort schließen
            queue.asyncAfter(deadline: .now() + 0.5) {
                self.connections.values.filter { $0.controllerID.map { !remaining.contains($0) } ?? false }.forEach { $0.close() }
            }
            updateAdvertisement()
            notifyState()
            return ok

        case 5: // auflisten
            var items: [(TLV8.Kind, Data)] = [(.state, TLV8.byte(2))]
            for (index, pairing) in identity.pairings.enumerated() {
                if index > 0 { items.append((.separator, Data())) }
                items.append((.identifier, Data(pairing.id.utf8)))
                items.append((.publicKey, pairing.publicKey))
                items.append((.permissions, TLV8.byte(pairing.admin ? 1 : 0)))
            }
            return TLV8.encode(items)

        default:
            return error(.unknown)
        }
    }

    // MARK: Gerätebeschreibung & Werte

    private func accessoryDatabase() -> [String: Any] {
        func info(_ iid: Int, _ type: String, _ value: String) -> [String: Any] {
            ["iid": iid, "type": type, "perms": ["pr"], "format": "string", "value": value]
        }
        let serial = identity.deviceID.replacingOccurrences(of: ":", with: "")
        return ["accessories": [[
            "aid": 1,
            "services": [
                ["iid": 1, "type": "3E", "characteristics": [
                    ["iid": Self.identifyIID, "type": "14", "perms": ["pw"], "format": "bool"],
                    info(3, "20", "MacCharge"),
                    info(4, "21", "MacCharge Sensor"),
                    info(5, "23", accessoryName),
                    info(6, "30", serial),
                    info(7, "52", firmware),
                ]],
                ["iid": 8, "type": "A2", "characteristics": [
                    info(9, "37", "1.1.0"),
                ]],
                ["iid": 10, "type": "86", "primary": true, "characteristics": [
                    ["iid": Self.occupancyIID, "type": "71", "perms": ["pr", "ev"], "format": "uint8",
                     "value": Int(occupied), "minValue": 0, "maxValue": 1, "minStep": 1, "valid-values": [0, 1]],
                    info(12, "23", "Mac aktiv"),
                ]],
            ],
        ]]]
    }

    private func value(for iid: Int) -> Any? {
        let serial = identity.deviceID.replacingOccurrences(of: ":", with: "")
        switch iid {
        case 3: return "MacCharge"
        case 4: return "MacCharge Sensor"
        case 5: return accessoryName
        case 6: return serial
        case 7: return firmware
        case 9: return "1.1.0"
        case Self.occupancyIID: return Int(occupied)
        case 12: return "Mac aktiv"
        default: return nil
        }
    }

    private func readCharacteristics(query: [String: String]) -> HAPResponse {
        let ids = (query["id"] ?? "").split(separator: ",").compactMap { pair -> (Int, Int)? in
            let parts = pair.split(separator: ".")
            guard parts.count == 2, let aid = Int(parts[0]), let iid = Int(parts[1]) else { return nil }
            return (aid, iid)
        }
        var results: [[String: Any]] = []
        var anyError = false
        for (aid, iid) in ids {
            if aid == 1, let value = value(for: iid) {
                results.append(["aid": aid, "iid": iid, "value": value])
            } else {
                anyError = true
                results.append(["aid": aid, "iid": iid, "status": -70409])
            }
        }
        if anyError {
            results = results.map { var r = $0; if r["status"] == nil { r["status"] = 0 }; return r }
            return .json(207, ["characteristics": results])
        }
        return .json(200, ["characteristics": results])
    }

    private func writeCharacteristics(_ body: Data, _ connection: HAPConnection) -> HAPResponse {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let items = json["characteristics"] as? [[String: Any]] else {
            return .json(400, ["status": -70410])
        }
        var results: [[String: Any]] = []
        var anyError = false
        for item in items {
            let aid = item["aid"] as? Int ?? 0
            let iid = item["iid"] as? Int ?? 0
            var status = 0
            if let ev = item["ev"] as? Bool {
                if aid == 1 && iid == Self.occupancyIID {
                    connection.setSubscribed(iid, ev)
                    Log.info("HomeKit: Statusmeldungen \(ev ? "abonniert" : "abbestellt") (\(connection.controllerID?.prefix(8) ?? "?")…) – Abonnenten: \(subscriberCount)")
                } else {
                    status = -70406
                }
            }
            if item["value"] != nil {
                if aid == 1 && iid == Self.identifyIID {
                    Log.info("HomeKit: Identifizieren angefordert")
                } else {
                    status = -70404
                }
            }
            if status != 0 { anyError = true }
            results.append(["aid": aid, "iid": iid, "status": status])
        }
        return anyError ? .json(207, ["characteristics": results]) : .empty(204)
    }

    // MARK: Hilfen

    static func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
    }

    /// HomeKit erwartet eine rein numerische Firmware-Version (z. B. „1.5.0“).
    private static func numericVersion(_ version: String) -> String {
        let parts = version.split(whereSeparator: { !$0.isNumber }).prefix(3).map(String.init)
        return parts.isEmpty ? "1.0.0" : parts.joined(separator: ".")
    }
}
