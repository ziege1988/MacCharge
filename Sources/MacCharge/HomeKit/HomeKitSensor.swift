import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

/// Brücke zwischen App und HomeKit-Server: Sensor „Mac aktiv“ für Home-App / Controller für HomeKit.
@MainActor
final class HomeKitSensor: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var isPaired = false
    @Published private(set) var controllers = 0
    @Published private(set) var connected = 0
    /// Bonjour-Anmeldung aktiv (sonst findet die Home-App MacCharge nicht).
    @Published private(set) var isAdvertised = false
    /// false = ein anderer Benutzer ist gerade aktiv und stellt den Sensor bereit.
    @Published var isSessionActive = true
    @Published private(set) var isActive = true
    @Published private(set) var setupCode = ""
    @Published private(set) var setupURI = ""

    private let settings: AppSettings
    private var server: HAPServer?

    init(settings: AppSettings) {
        self.settings = settings
    }

    /// Fester Setup-Code nur für automatisierte Tests.
    private static var testCode: String? { ProcessInfo.processInfo.environment["MACCHARGE_HAP_TEST_CODE"] }

    func start() {
        guard server == nil, isSessionActive else { return }
        let identity = HAPIdentity.load() ?? {
            let fresh = HAPIdentity.generate(setupCode: Self.testCode)
            fresh.save()
            return fresh
        }()
        setupCode = identity.setupCode
        setupURI = identity.setupURI
        isPaired = identity.isPaired
        controllers = identity.pairings.count

        let server = HAPServer(identity: identity, accessoryName: "Mac", firmware: AppInfo.version)
        server.onStateChange = { [weak self] paired, count, connected in
            self?.isPaired = paired
            self?.controllers = count
            self?.connected = connected
        }
        server.onAdvertisedChange = { [weak self] on in self?.isAdvertised = on }
        self.server = server
        server.setOccupied(true)
        isActive = true
        server.start()
        isRunning = true

        // Nur für automatisierte Tests: Zustand regelmäßig wechseln
        if ProcessInfo.processInfo.environment["MACCHARGE_TEST_HAP_TOGGLE"] == "1" {
            Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    await self.setActive(!self.isActive)
                }
            }
        }
    }

    func stop() {
        server?.stop()
        server = nil
        isRunning = false
        connected = 0
        isAdvertised = false
    }

    /// Setzt „Mac aktiv“ und wartet, bis die Meldung an alle HomeKit-Geräte verschickt ist (max. 3 s).
    /// Meldet zusätzlich per Webhook (z. B. Trigger-URL eines Controller-Workflows), falls eingerichtet.
    func setActive(_ active: Bool) async {
        isActive = active
        // Webhook und HomeKit parallel, damit beim Ausschalten keine Zeit verloren geht
        let url = active ? settings.webhookActive : settings.webhookInactive
        async let hook: String = PresenceWebhook.call(url, label: active ? "Mac aktiv" : "Mac inaktiv")
        if let server, settings.homeKitEnabled {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                server.setOccupied(active) { continuation.resume() }
            }
            // kleiner Puffer, damit die Steuerzentrale die Meldung sicher verarbeitet
            if !active { try? await Task.sleep(nanoseconds: 700_000_000) }
        }
        _ = await hook
    }

    /// Entfernt alle Kopplungen und erzeugt eine neue Identität (neuer Code, neues Gerät für HomeKit).
    func resetPairing() {
        stop()
        try? FileManager.default.removeItem(at: HAPIdentity.fileURL)
        Log.info("HomeKit: Kopplung zurückgesetzt – neue Identität")
        if settings.homeKitEnabled { start() }
    }

    /// QR-Code zum Scannen in der Home-App.
    var qrImage: NSImage? {
        guard !setupURI.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(setupURI.utf8)
        filter.correctionLevel = "Q"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
