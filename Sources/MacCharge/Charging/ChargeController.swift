import Foundation
import Combine

/// Steuert das Laden: Steckdose AUS bei >= Obergrenze, EIN bei <= Untergrenze.
/// Dazwischen wird nichts geschaltet (Hysterese), damit die Steckdose nicht ständig klickt.
@MainActor
final class ChargeController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case switching(Bool)
        case error(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// Zuletzt bekannter Zustand der Steckdose (aus Gerät oder aus Netzteil-Erkennung abgeleitet).
    @Published private(set) var plugOn: Bool?
    @Published private(set) var plugPower: Double?
    @Published private(set) var plugUnreachable = false
    /// Manuelles Schalten pausiert die Automatik für diese Zeit.
    @Published private(set) var manualHoldUntil: Date?
    /// Einmalig auf 100 % laden.
    @Published var fullChargeOnce = false
    @Published private(set) var lastAction: String = "–"

    private let settings: AppSettings
    private let monitor: SystemMonitor
    private var timer: Timer?
    private var pendingTarget: Bool?
    private var pendingSince: Date?
    private var retries = 0
    private var busy = false
    private var cancellables = Set<AnyCancellable>()
    /// Nach endgültig fehlgeschlagenem Schalten: Automatik ruht, bis sich das Netzteilsignal
    /// ändert oder manuell geschaltet wird (verhindert Dauer-Umschalten, z. B. bei abgezogenem Kabel).
    @Published private(set) var faultLock: Bool?
    /// Bis wann die Fehlersperre gilt – danach wird erneut versucht (1, 2, 5, dann alle 10 min).
    @Published private(set) var faultLockUntil: Date?
    private var faultCount = 0
    private static let retryDelays: [TimeInterval] = [60, 120, 300, 600]
    /// Nach dem Start kurz warten, bis Home-Dienste/Kurzbefehle bereit sind.
    private var startedAt = Date()
    private static let startupDelay: TimeInterval = 15
    private var lastSkipLog = Date.distantPast
    /// Andere Benutzersitzung ist aktiv (schneller Benutzerwechsel): diese Instanz schaltet nicht.
    @Published var isSuspended = false

    static let manualHoldMinutes: Double = 30
    private static let verifyAfter: TimeInterval = 15
    private static let maxRetries = 3

    init(settings: AppSettings, monitor: SystemMonitor) {
        self.settings = settings
        self.monitor = monitor
    }

    var effectiveUpperLimit: Int { fullChargeOnce ? 100 : settings.upperLimit }

    var isAutomationPaused: Bool {
        if faultLock != nil { return true }
        if let until = manualHoldUntil, until > Date() { return true }
        return false
    }

    func start() {
        startedAt = Date()
        let b = monitor.battery
        Log.info("Start: Akku \(b.percent) %, Netzbetrieb \(b.externalPower ? "ja" : "nein") – Automatik prüft in \(Int(Self.startupDelay)) s")
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.evaluate() }
        }
        Task { await evaluate() }

        // Ändert der Nutzer Grenzen oder Automatik, gilt die neue Regel sofort:
        // eine manuelle Pause bzw. Fehlersperre wird aufgehoben und neu ausgewertet.
        Publishers.Merge3(settings.$upperLimit.dropFirst().map { _ in () },
                          settings.$lowerLimit.dropFirst().map { _ in () },
                          settings.$automationEnabled.dropFirst().filter { $0 }.map { _ in () })
            .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] in
                guard let self else { return }
                self.manualHoldUntil = nil
                self.faultLock = nil; self.faultLockUntil = nil; self.faultCount = 0
                if case .error = self.phase { self.phase = .idle }
                Task { await self.evaluate() }
            }
            .store(in: &cancellables)
    }

    /// Kurzer Klartext, was die Automatik als Nächstes tut (für die Statuszeile).
    var nextActionHint: String {
        let b = monitor.battery
        guard settings.automationEnabled else { return "Automatik aus" }
        guard b.hasBattery else { return "Kein Akku" }
        if b.externalPower {
            return "Strom aus bei ≥ \(effectiveUpperLimit) % · jetzt \(b.percent) %"
        }
        return "Strom ein bei ≤ \(settings.lowerLimit) % · jetzt \(b.percent) %"
    }

    func makePlug() -> PlugController {
        switch settings.backend {
        case .shortcuts:
            return ShortcutsPlug(onName: settings.shortcutOn, offName: settings.shortcutOff,
                                 toggleName: isToggleMode ? settings.shortcutToggle : nil)
        case .refossLocal:
            return RefossPlug(host: settings.refossHost, switchID: settings.refossSwitchID,
                              user: settings.refossUser, password: settings.refossPassword)
        }
    }

    /// Umschalt-Kurzbefehl: Zustand ist nur über das Netzteilsignal bekannt.
    var isToggleMode: Bool { settings.backend == .shortcuts && settings.shortcutMode == .toggle }

    // MARK: Manuelle Bedienung

    func manualSwitch(_ on: Bool) {
        faultLock = nil; faultLockUntil = nil; faultCount = 0
        manualHoldUntil = Date().addingTimeInterval(Self.manualHoldMinutes * 60)
        Task { await send(on, reason: on ? "Manuell eingeschaltet" : "Manuell ausgeschaltet") }
    }

    func resumeAutomation() {
        manualHoldUntil = nil
        faultLock = nil; faultLockUntil = nil; faultCount = 0
        Task { await evaluate() }
    }

    func startFullChargeOnce() {
        faultLock = nil; faultLockUntil = nil; faultCount = 0
        fullChargeOnce = true
        manualHoldUntil = nil
        Task { await send(true, reason: "Einmalig auf 100 %") }
    }

    // MARK: Regelkreis

    func evaluate() async {
        guard !busy, !isSuspended else { return }
        let battery = monitor.battery
        await refreshPlugStatus(battery: battery)

        if let until = manualHoldUntil, until <= Date() { manualHoldUntil = nil }
        if fullChargeOnce && (battery.percent >= 100 || battery.fullyCharged) { fullChargeOnce = false }

        // Ausstehenden Schaltbefehl über das Netzteil-Signal verifizieren
        if let target = pendingTarget, let since = pendingSince {
            if battery.externalPower == target {
                pendingTarget = nil; retries = 0
                faultCount = 0
                phase = .idle
                Log.info("Schalten bestätigt: Netzteil \(target ? "liefert Strom" : "aus")")
            } else if Date().timeIntervalSince(since) > Self.verifyAfter {
                // Umschalt-Kurzbefehl nie wiederholen – ein zweiter Aufruf würde zurückschalten
                let maxRetries = isToggleMode ? 0 : Self.maxRetries
                if retries < maxRetries {
                    retries += 1
                    await send(target, reason: "Wiederholung \(retries)/\(maxRetries)")
                    return
                } else {
                    pendingTarget = nil; retries = 0
                    faultLock = battery.externalPower
                    let delay = Self.retryDelays[min(faultCount, Self.retryDelays.count - 1)]
                    faultCount += 1
                    faultLockUntil = Date().addingTimeInterval(delay)
                    phase = .error(target ? "Netzteil liefert keinen Strom – neuer Versuch in \(Int(delay / 60)) min"
                                          : "Steckdose hat nicht abgeschaltet – neuer Versuch in \(Int(delay / 60)) min")
                    Log.info("Schalten nicht bestätigt (Ziel: \(target ? "ein" : "aus")) – neuer Versuch in \(Int(delay / 60)) min")
                }
            }
        }

        // Sperre aufheben, sobald sich das Netzteilsignal ändert (z. B. Kabel wieder eingesteckt)
        if let lock = faultLock, lock != battery.externalPower {
            faultLock = nil; faultLockUntil = nil; faultCount = 0
            if case .error = phase { phase = .idle }
        }
        // Sperre abgelaufen → erneut versuchen (der Umschalt-Modus prüft vorher am Netzteil, ob nötig)
        if faultLock != nil, let until = faultLockUntil, until <= Date() {
            Log.info("Fehlersperre abgelaufen – neuer Schaltversuch")
            faultLock = nil; faultLockUntil = nil
            if case .error = phase { phase = .idle }
        }

        // Nach dem Start kurz warten, bis Home-Dienste und Kurzbefehle bereit sind
        guard Date().timeIntervalSince(startedAt) >= Self.startupDelay else { return }

        let needsAction = battery.hasBattery &&
            ((battery.percent <= settings.lowerLimit && !battery.externalPower) ||
             (battery.percent >= effectiveUpperLimit && battery.externalPower && !fullChargeOnce))
        guard settings.automationEnabled, battery.hasBattery, !isAutomationPaused,
              pendingTarget == nil, faultLock == nil else {
            // Transparenz: warum trotz Unter-/Überschreitung nicht geschaltet wird (max. alle 5 min)
            if needsAction, Date().timeIntervalSince(lastSkipLog) > 300 {
                lastSkipLog = Date()
                let why = !settings.automationEnabled ? "Automatik ist ausgeschaltet"
                    : faultLock != nil ? "Fehlersperre bis \(faultLockUntil.map { Self.timeFormatter.string(from: $0) } ?? "?")"
                    : manualHoldUntil != nil ? "manuell pausiert bis \(Self.timeFormatter.string(from: manualHoldUntil!))"
                    : pendingTarget != nil ? "warte auf Bestätigung des letzten Schaltbefehls" : "unbekannt"
                Log.info("Akku \(battery.percent) %, Netzbetrieb \(battery.externalPower ? "ja" : "nein") – nicht geschaltet: \(why)")
            }
            return
        }

        let upper = effectiveUpperLimit
        let lower = settings.lowerLimit
        if battery.percent >= upper && battery.externalPower && !fullChargeOnce {
            await send(false, reason: "\(battery.percent) % ≥ \(upper) % → Laden aus")
        } else if battery.percent <= lower && !battery.externalPower {
            await send(true, reason: "\(battery.percent) % ≤ \(lower) % → Laden ein")
        } else if fullChargeOnce && !battery.externalPower {
            await send(true, reason: "Einmalig auf 100 %")
        }
    }

    private func send(_ on: Bool, reason: String) async {
        if SystemMonitor.demoMode {
            // Demo-Modus schaltet niemals die echte Steckdose
            lastAction = "Demo · würde \(on ? "einschalten" : "ausschalten"): \(reason)"
            return
        }
        // Umschalt-Modus: nur schalten, wenn der Ist-Zustand (Netzteil) vom Ziel abweicht
        if isToggleMode && monitor.battery.externalPower == on {
            lastAction = "\(Self.timeFormatter.string(from: Date())) · Strom ist bereits \(on ? "ein" : "aus")"
            plugOn = on
            return
        }
        busy = true
        defer { busy = false }
        phase = .switching(on)
        do {
            try await makePlug().setPower(on)
            plugOn = on
            plugUnreachable = false
            pendingTarget = on
            pendingSince = Date()
            lastAction = "\(Self.timeFormatter.string(from: Date())) · \(reason)"
            Log.info(reason)
        } catch {
            plugUnreachable = true
            phase = .error(error.localizedDescription)
            lastAction = "\(Self.timeFormatter.string(from: Date())) · Fehler: \(error.localizedDescription)"
            Log.info("Schalten fehlgeschlagen: \(error.localizedDescription)")
        }
    }

    private func refreshPlugStatus(battery: BatteryReading) async {
        if settings.backend == .refossLocal, !settings.refossHost.isEmpty {
            do {
                if let status = try await makePlug().status() {
                    plugOn = status.isOn ?? plugOn
                    plugPower = status.powerWatts
                    plugUnreachable = false
                    if case .error = phase, pendingTarget == nil { phase = .idle }
                }
            } catch {
                plugUnreachable = true
                plugPower = nil
            }
        } else {
            plugPower = nil
            if pendingTarget == nil { plugOn = battery.externalPower }
        }
    }

    // MARK: Herunterfahren / Ruhezustand

    /// Schaltet den Strom vor dem Herunterfahren bzw. Einschlafen ab – ohne Verifikation
    /// (danach läuft MacCharge nicht mehr) und mit Zeitlimit, damit macOS nicht hängt.
    /// Gibt true zurück, wenn ein Schaltbefehl gesendet wurde.
    @discardableResult
    /// - Parameter shutdown: true bei Herunterfahren/Neustart/Abmelden – dann wird, falls eingerichtet,
    ///   der eigene Kurzbefehl (z. B. „MacCharge ausschalten“) statt der normalen Steuerung ausgeführt.
    func switchOffForPowerEvent(reason: String, timeout: TimeInterval, shutdown: Bool = false) async -> Bool {
        let b = monitor.battery
        Log.info("\(reason): Netzbetrieb=\(b.externalPower), Akku \(b.percent) %, Modus \(isToggleMode ? "Umschalten" : "Ein/Aus")")
        guard !SystemMonitor.demoMode else { return false }
        guard b.externalPower else {
            Log.info("\(reason): kein Netzbetrieb – nichts zu tun")
            return false
        }
        // Eigener Kurzbefehl schaltet per Umschalten – deshalb oben die Prüfung auf Netzbetrieb.
        let custom = settings.shutdownShortcut.trimmingCharacters(in: .whitespaces)
        let plug: PlugController
        if shutdown && settings.backend == .shortcuts && !custom.isEmpty {
            Log.info("\(reason): eigener Kurzbefehl „\(custom)“")
            plug = ShortcutsPlug(onName: custom, offName: custom, toggleName: custom)
        } else {
            plug = makePlug()
        }
        let finished = await withTaskGroup(of: Bool.self) { group -> Bool in
            group.addTask {
                do { try await plug.setPower(false); return true } catch { return false }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        plugOn = false
        Log.info("\(reason): Schaltbefehl \(finished ? "übergeben" : "NICHT übergeben (Fehler/Zeitüberschreitung)")")

        // Erst weitermachen, wenn der Mac wirklich „kein Netzteil“ meldet – sonst ginge der
        // Schaltbefehl beim sofortigen Ausschalten womöglich verloren.
        let confirmed = finished ? await waitForPowerLoss(seconds: 20) : nil
        let note: String
        switch confirmed {
        case .some(let seconds): note = String(format: "Strom weg nach %.1f s ✓", seconds)
        case .none: note = finished ? "Strom nach 20 s noch da ‼️" : "nicht bestätigt"
        }
        lastAction = "\(Self.timeFormatter.string(from: Date())) · \(reason) · \(note)"
        Log.info("\(reason): \(note)")
        return true
    }

    /// Wartet, bis das Netzteil keinen Strom mehr liefert. Gibt die Dauer zurück oder nil bei Zeitüberschreitung.
    private func waitForPowerLoss(seconds: Double) async -> Double? {
        let start = Date()
        while Date().timeIntervalSince(start) < seconds {
            if !BatterySensor.sample().externalPower { return Date().timeIntervalSince(start) }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return nil
    }

    /// Nach dem Aufwachen sofort neu bewerten (z. B. Akku im Schlaf gesunken).
    func didWake() {
        pendingTarget = nil
        retries = 0
        Task { await evaluate() }
    }

    /// Verbindungstest aus den Einstellungen.
    func testConnection() async -> String {
        do {
            switch settings.backend {
            case .shortcuts:
                let all = await ShortcutsPlug.availableShortcuts()
                let names = isToggleMode ? [settings.shortcutToggle] : [settings.shortcutOn, settings.shortcutOff]
                let missing = names.filter { !all.contains($0) }
                if !missing.isEmpty { return "‼️ Nicht gefunden: \(missing.joined(separator: ", "))" }
                return isToggleMode ? "✅ Kurzbefehl „\(settings.shortcutToggle)“ gefunden."
                                    : "✅ Beide Kurzbefehle gefunden."
            case .refossLocal:
                let plug = RefossPlug(host: settings.refossHost, switchID: settings.refossSwitchID,
                                      user: settings.refossUser, password: settings.refossPassword)
                let info = try await plug.deviceInfo()
                let status = try await plug.status()
                let model = info["model"] ?? info["name"] ?? "Refoss"
                let state = status?.isOn.map { $0 ? "EIN" : "AUS" } ?? "?"
                let watts = status?.powerWatts.map { String(format: "%.1f W", $0) } ?? "–"
                return "✅ \(model) erreichbar · \(state) · \(watts)"
            }
        } catch {
            return "‼️ \(error.localizedDescription)"
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
}
