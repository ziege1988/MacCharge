import AppKit
import SwiftUI
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let settings = AppSettings.shared
    private(set) lazy var monitor = SystemMonitor(settings: settings)
    private(set) lazy var charger = ChargeController(settings: settings, monitor: monitor)
    private(set) lazy var updater = UpdateManager(settings: settings)
    private(set) lazy var homeKit = HomeKitSensor(settings: settings)
    private(set) lazy var powerActions = PowerActionController(settings: settings, charger: charger, homeKit: homeKit)
    private var powerWidget: PowerWidgetWindow?
    private(set) lazy var ejector = DriveEjector()

    private var widget: WidgetWindow?
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var cancellables = Set<AnyCancellable>()
    private let powerEvents = PowerEvents()
    /// Ist dieser Benutzer gerade am Bildschirm aktiv? Nur dann wird geschaltet und der HomeKit-Sensor bereitgestellt
    /// (bei mehreren angemeldeten Benutzern läuft MacCharge mehrfach – sonst würde doppelt umgeschaltet).
    private var isSessionActive = AppDelegate.consoleSessionActive()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Nur eine MacCharge pro Benutzer: zwei Instanzen würden doppelt schalten und
        // ihre Widgets übereinanderlegen (dann landen Klicks im falschen Fenster).
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty {
            Log.info("MacCharge läuft bereits (PID \(others.map { String($0.processIdentifier) }.joined(separator: ", "))) – diese zweite Instanz beendet sich")
            NSApp.terminate(nil)
            return
        }

        settings.normalizeLimits()

        monitor.plugPowerProvider = { [weak self] in self?.charger.plugPower }
        monitor.plugFaultProvider = { [weak self] in
            guard let self else { return false }
            if self.charger.plugUnreachable { return true }
            if case .error = self.charger.phase { return true }
            return false
        }

        monitor.start()
        charger.isSuspended = !isSessionActive
        homeKit.isSessionActive = isSessionActive
        charger.start()
        updater.start()
        if settings.homeKitEnabled { homeKit.start() }
        if isSessionActive, !settings.webhookActive.isEmpty {
            Task { _ = await PresenceWebhook.call(settings.webhookActive, label: "Mac aktiv (Start)") }
        }
        setupSessionObservers()
        LaunchAtLogin.apply(settings.launchAtLogin)

        setupWidget()
        setupPowerWidget()
        setupStatusItem()
        observeSettings()
        setupPowerEvents()
    }

    // MARK: Mehrere Benutzer (schneller Benutzerwechsel)

    nonisolated static func consoleSessionActive() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return info["kCGSSessionOnConsoleKey"] as? Bool ?? true
    }

    private func setupSessionObservers() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(sessionBecameActive),
                           name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(sessionResigned),
                           name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        if !isSessionActive {
            Log.info("Sitzung beim Start nicht als aktiv gemeldet – prüfe die nächsten 2 Minuten erneut")
            // Direkt nach dem Anmelden meldet macOS die Sitzung manchmal verzögert als aktiv
            sessionRecheckCount = 0
            sessionRecheckTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.recheckSession() }
            }
        }
    }

    private var sessionRecheckTimer: Timer?
    private var sessionRecheckCount = 0

    private func recheckSession() {
        sessionRecheckCount += 1
        if isSessionActive || sessionRecheckCount > 24 {
            sessionRecheckTimer?.invalidate(); sessionRecheckTimer = nil
            return
        }
        if Self.consoleSessionActive() {
            sessionRecheckTimer?.invalidate(); sessionRecheckTimer = nil
            sessionBecameActive()
        }
    }

    @objc private func sessionResigned() {
        Log.info("Benutzerwechsel: diese Sitzung ist nicht mehr aktiv – Steuerung und HomeKit pausiert")
        isSessionActive = false
        charger.isSuspended = true
        homeKit.isSessionActive = false
        homeKit.stop()   // Sensorzustand bleibt „aktiv“ – der andere Benutzer übernimmt
    }

    @objc private func sessionBecameActive() {
        Log.info("Benutzerwechsel: diese Sitzung ist jetzt aktiv – Steuerung und HomeKit übernommen")
        isSessionActive = true
        charger.isSuspended = false
        homeKit.isSessionActive = true
        if settings.homeKitEnabled {
            // dem anderen Benutzer kurz Zeit geben, den Port freizugeben
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.isSessionActive else { return }
                self.homeKit.start()
            }
        }
        Task { await charger.evaluate() }
    }

    // MARK: Herunterfahren & Ruhezustand

    private func setupPowerEvents() {
        Log.info("MacCharge \(AppInfo.version) gestartet (Sitzung aktiv: \(isSessionActive))")
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(willPowerOff(_:)),
                                                          name: NSWorkspace.willPowerOffNotification, object: nil)

        powerEvents.onWillSleep = { [weak self] done in
            Task { @MainActor in
                guard let self, self.isSessionActive else { done(); return }
                let b = self.monitor.battery
                Log.info("Ruhezustand angekündigt (Netzbetrieb=\(b.externalPower), Akku \(b.percent) %)")
                if self.settings.homeKitSleepInactive {
                    await self.homeKit.setActive(false)
                }
                // Nicht abschalten, wenn der Akku ohnehin niedrig ist – sonst wacht man mit leerem Akku auf
                if self.settings.offOnSleep, b.externalPower, b.percent > self.settings.lowerLimit {
                    await self.charger.switchOffForPowerEvent(reason: "Ruhezustand → Strom aus", timeout: 15)
                }
                done()
            }
        }
        powerEvents.onDidWake = { [weak self] in
            Task { @MainActor in
                guard let self, self.isSessionActive else { return }
                Log.info("Aufgewacht – Automatik prüft neu")
                self.charger.didWake()
                // kurz warten, bis das WLAN wieder verbunden ist
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await self.homeKit.setActive(true)
            }
        }
        powerEvents.start()
    }

    /// Erstes Signal beim Herunterfahren/Neustart/Abmelden: sofort abschalten, solange
    /// WLAN, Home-Dienste und Kurzbefehle noch laufen.
    @objc private func willPowerOff(_ note: Notification) {
        // Der genaue Grund (Ausschalten/Neustart/Abmelden) steht erst in der Quit-Anfrage fest –
        // dort wird nacheinander gemeldet und geschaltet.
        Log.info("macOS meldet: Herunterfahren / Neustart / Abmelden (aktive Sitzung: \(isSessionActive))")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let reason = Self.quitReason()
        Log.info("Beenden angefordert (Grund: \(reason ?? "MacCharge beenden"))")
        // Nur die aktive Sitzung schaltet – sonst würden mehrere Benutzer doppelt umschalten
        let systemQuit = reason != nil && isSessionActive
        guard systemQuit || powerActions.shutdownTask != nil || powerActions.presenceTask != nil else {
            return .terminateNow   // normales Beenden oder Update: nichts schalten
        }
        Task { @MainActor in
            if let reason, systemQuit {
                // 1) zuerst Strom aus und abwarten (läuft nur einmal, auch wenn das Power-Widget schon geschaltet hat)
                self.powerActions.startShutdownSwitchOff(trigger: reason)
                await self.powerActions.shutdownTask?.value
                // 2) danach „Mac inaktiv“ – nur beim Ausschalten, nicht bei Abmelden/Neustart
                if reason == "Herunterfahren" { self.powerActions.reportShutdownInactive() }
            }
            await self.powerActions.presenceTask?.value
            await self.powerActions.shutdownTask?.value
            Log.info("Bereit zum Beenden")
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Liest aus der Quit-Anfrage von macOS, ob heruntergefahren/neu gestartet/abgemeldet wird.
    private static func quitReason() -> String? {
        func code(_ s: String) -> OSType { s.utf8.reduce(0) { ($0 << 8) | OSType($1) } }
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let value = event.attributeDescriptor(forKeyword: code("why?"))?.enumCodeValue else { return nil }
        switch value {
        case code("shut"): return "Herunterfahren"
        case code("rest"): return "Neustart"
        case code("rlgo"), code("logo"): return "Abmelden"
        default: return nil
        }
    }

    /// Menüpunkt: erst Strom aus, dann ausschalten (ohne zweiten Klick).
    @objc private func shutDownWithPowerOff() {
        powerActions.perform(.shutdown)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWidget()
        return true
    }

    // MARK: Widget

    private func setupWidget() {
        let window = WidgetWindow(layout: settings.layout)
        window.contentView = makeHostingView(layout: settings.layout, splash: true)
        window.menu = contextMenu()
        window.contentView?.menu = window.menu
        window.applyBehavior(levelMode: settings.windowLevel, allSpaces: settings.showOnAllSpaces)
        window.alphaValue = settings.widgetOpacity
        window.orderFrontRegardless()
        widget = window

        // Nur für automatisierte Tests: Darstellung zur Laufzeit umschalten
        if ProcessInfo.processInfo.environment["MACCHARGE_TEST_EJECT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                Task { await self?.ejector.ejectAll() }
            }
        }
        if ProcessInfo.processInfo.environment["MACCHARGE_TEST_OPEN_SETTINGS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.openSettings() }
        }
        if ProcessInfo.processInfo.environment["MACCHARGE_TEST_TOGGLE_LAYOUT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.toggleLayout() }
        }
    }

    /// Baut die SwiftUI-Ansicht für eine Darstellung. Die Fenstergröße bestimmt allein
    /// WidgetWindow (sizingOptions = []), sonst würde SwiftUI das Fenster auf die alte Größe festnageln.
    private func makeHostingView(layout: WidgetLayout, splash: Bool) -> NSView {
        let root = RootView(layout: layout, showSplash: splash,
                            openSettings: { [weak self] in self?.openSettings() })
            .environmentObject(settings)
            .environmentObject(monitor)
            .environmentObject(charger)
            .environmentObject(updater)
            .environmentObject(monitor.history)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: layout.size)
        hosting.autoresizingMask = [.width, .height]
        hosting.appearance = NSAppearance(named: .darkAqua)
        return hosting
    }

    private func switchLayout(to layout: WidgetLayout) {
        guard let widget, widget.layout != layout else { return }
        let hosting = makeHostingView(layout: layout, splash: false)
        hosting.menu = widget.menu
        widget.contentView = hosting
        widget.apply(layout: layout)
        widget.orderFrontRegardless()
    }

    // MARK: Power-Widget

    private func setupPowerWidget() {
        let window = PowerWidgetWindow()
        let view = PowerWidgetView()
            .environmentObject(powerActions)
            .environmentObject(monitor)
            .environmentObject(ejector)
        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: PowerWidgetWindow.size)
        hosting.autoresizingMask = [.width, .height]
        hosting.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.menu = contextMenu()
        hosting.menu = window.menu
        window.alphaValue = settings.widgetOpacity
        powerWidget = window
        let f = window.frame
        Log.info("Power-Widget-Fenster x=\(Int(f.minX)) y=\(Int(f.minY)) w=\(Int(f.width)) h=\(Int(f.height)) (Ebene: \(settings.windowLevel.rawValue))")
        applyWindowBehavior()
        if settings.showPowerWidget { window.orderFrontRegardless() }
        // Diagnose: welche fremden Fenster liegen über dem Power-Widget (und fangen ggf. Klicks ab)?
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.logWindowsAbovePowerWidget() }
        setupKeepWidgetsInFront()
    }

    // MARK: Widgets vorn halten
    // Andere Programme (z. B. „Übersicht“) nutzen dieselbe Fenster-Ebene und legen beim Anmelden
    // ihr unsichtbares Fenster über unsere Widgets – dann kommen Klicks nicht mehr an.
    // Lösung: unsere Widgets innerhalb ihrer Ebene regelmäßig wieder nach vorn holen
    // (hinter normalen Programmfenstern bleiben sie trotzdem).
    private var frontTimer: Timer?

    private func setupKeepWidgetsInFront() {
        for delay in [3.0, 10, 30, 60, 120] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.bringWidgetsToFront() }
        }
        frontTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.bringWidgetsToFront() }
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            center.addObserver(self, selector: #selector(bringWidgetsToFrontDelayed), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(bringWidgetsToFrontDelayed),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // Zur Kontrolle: nach 2 Minuten erneut protokollieren, was über dem Power-Widget liegt
        DispatchQueue.main.asyncAfter(deadline: .now() + 125) { [weak self] in self?.logWindowsAbovePowerWidget() }
    }

    @objc private func bringWidgetsToFrontDelayed() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.bringWidgetsToFront() }
    }

    private func bringWidgetsToFront() {
        if let widget, widget.isVisible { widget.orderFrontRegardless() }
        if let powerWidget, powerWidget.isVisible, settings.showPowerWidget { powerWidget.orderFrontRegardless() }
    }

    /// Protokolliert sichtbare Fenster anderer Programme, die über dem Power-Widget liegen.
    private func logWindowsAbovePowerWidget() {
        guard let window = powerWidget, window.isVisible,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return }
        // CG-Koordinaten: Ursprung oben links auf dem Hauptbildschirm
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        let f = window.frame
        let ours = CGRect(x: f.minX, y: mainHeight - f.maxY, width: f.width, height: f.height)
        var above: [String] = []
        for info in list {   // Reihenfolge: vorne → hinten
            if (info[kCGWindowNumber as String] as? Int) == window.windowNumber { break }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.intersects(ours) else { continue }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            let owner = info[kCGWindowOwnerName as String] as? String ?? "?"
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let cover = bounds.intersection(ours)
            above.append("\(owner) (Ebene \(layer), Deckkraft \(String(format: "%.2f", alpha)), überdeckt \(Int(cover.width))×\(Int(cover.height)))")
        }
        Log.info(above.isEmpty ? "Power-Widget: kein fremdes Fenster darüber"
                               : "Power-Widget: Fenster darüber → " + above.prefix(6).joined(separator: "; "))
    }

    @objc private func togglePowerWidget() {
        settings.showPowerWidget.toggle()
    }

    private func applyWindowBehavior() {
        widget?.applyBehavior(levelMode: settings.windowLevel, allSpaces: settings.showOnAllSpaces)
        powerWidget?.level = widget?.level ?? .normal
        powerWidget?.collectionBehavior = widget?.collectionBehavior ?? []
    }

    @objc func showWidget() {
        widget?.orderFrontRegardless()
    }

    @objc private func toggleWidget() {
        guard let widget else { return }
        widget.isVisible ? widget.orderOut(nil) : widget.orderFrontRegardless()
    }

    @objc private func toggleLayout() {
        settings.layout = settings.layout == .tall ? .bar : .tall
    }

    @objc private func resetWidgetPosition() {
        widget?.resetPosition()
        widget?.orderFrontRegardless()
        powerWidget?.resetPosition()
    }

    // MARK: Einstellungen

    @objc func openSettings() {
        if settingsWindow == nil {
            let view = SettingsView()
                .environmentObject(settings)
                .environmentObject(charger)
                .environmentObject(updater)
                .environmentObject(monitor)
                .environmentObject(homeKit)
            let controller = NSHostingController(rootView: view)
            let window = NSWindow(contentViewController: controller)
            window.title = "MacCharge Einstellungen"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            settingsWindow = window
        }
        guard let window = settingsWindow else { return }
        // Erst die echte Größe herstellen (SwiftUI legt sie sonst erst nach dem Anzeigen fest) …
        if let view = window.contentViewController?.view {
            view.layoutSubtreeIfNeeded()
            let fitting = view.fittingSize
            if fitting.width > 0, fitting.height > 0 { window.setContentSize(fitting) }
        }
        // … dann zentrieren, anzeigen und nach dem ersten Layout nochmals exakt zentrieren.
        centerOnActiveScreen(window)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self, weak window] in
            guard let window else { return }
            self?.centerOnActiveScreen(window)
        }
    }

    /// Setzt ein Fenster exakt in die Mitte des Bildschirms, auf dem sich gerade der Mauszeiger
    /// befindet (also dort, wo man auf das Zahnrad geklickt hat) – bei jedem Öffnen.
    private func centerOnActiveScreen(_ window: NSWindow) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let vf = screen?.visibleFrame else { window.center(); return }
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(x: (vf.midX - size.width / 2).rounded(),
                                      y: (vf.midY - size.height / 2).rounded()))
    }

    // MARK: Menü

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Einstellungen …", action: #selector(openSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Widget ein-/ausblenden", action: #selector(toggleWidget), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Darstellung wechseln (Widget/Leiste)", action: #selector(toggleLayout), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Power-Widget ein-/ausblenden", action: #selector(togglePowerWidget), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Widget-Positionen zurücksetzen", action: #selector(resetWidgetPosition), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Strom aus & Mac ausschalten …", action: #selector(shutDownWithPowerOff), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "MacCharge beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "bolt.batteryblock", accessibilityDescription: "MacCharge")
        item.button?.imagePosition = .imageLeading
        item.menu = contextMenu()
        statusItem = item

        // Akkustand in der Menüleiste
        monitor.$battery
            .map { $0.hasBattery ? "\($0.percent) %" : "" }
            .removeDuplicates()
            .sink { [weak item] text in item?.button?.title = text }
            .store(in: &cancellables)
    }

    private func observeSettings() {
        settings.$windowLevel.combineLatest(settings.$showOnAllSpaces)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.applyWindowBehavior() }
            .store(in: &cancellables)
        settings.$layout
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] layout in self?.switchLayout(to: layout) }
            .store(in: &cancellables)
        settings.$widgetOpacity
            .dropFirst()
            .sink { [weak self] value in
                self?.widget?.alphaValue = value
                self?.powerWidget?.alphaValue = value
            }
            .store(in: &cancellables)
        settings.$showPowerWidget
            .dropFirst()
            .sink { [weak self] show in
                show ? self?.powerWidget?.orderFrontRegardless() : self?.powerWidget?.orderOut(nil)
            }
            .store(in: &cancellables)
        settings.$homeKitShared
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.settings.homeKitEnabled else { return }
                self.homeKit.stop()
                self.homeKit.start()
            }
            .store(in: &cancellables)
        settings.$homeKitEnabled
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] on in on ? self?.homeKit.start() : self?.homeKit.stop() }
            .store(in: &cancellables)
        settings.$launchAtLogin
            .dropFirst()
            .removeDuplicates()
            .sink { LaunchAtLogin.apply($0) }
            .store(in: &cancellables)
    }
}
