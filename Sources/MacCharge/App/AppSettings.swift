import Foundation
import CoreGraphics
import Combine

enum PlugBackend: String, CaseIterable, Identifiable {
    case shortcuts   // Apple Home / HomeKit über die Kurzbefehle-App
    case refossLocal // Refoss Open API (JSON-RPC über HTTP im lokalen Netz)

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shortcuts: return "Apple Home (Kurzbefehle)"
        case .refossLocal: return "Refoss lokal (Open API)"
        }
    }
}

enum WidgetLayout: String, CaseIterable, Identifiable {
    case tall   // kompaktes Hochformat
    case bar    // flache, breite Leiste (z. B. oben am Zweitbildschirm)

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tall: return "Hochformat (Widget)"
        case .bar: return "Leiste (flach & breit)"
        }
    }

    var size: CGSize {
        switch self {
        case .tall: return CGSize(width: 288, height: 548)
        case .bar: return CGSize(width: 1010, height: 64)
        }
    }

    var cornerRadius: CGFloat { self == .tall ? 20 : 14 }
}

enum ShortcutMode: String, CaseIterable, Identifiable {
    case toggle    // ein Kurzbefehl, der die Steckdose umschaltet
    case separate  // zwei Kurzbefehle: Ein / Aus

    var id: String { rawValue }

    var title: String {
        switch self {
        case .toggle: return "Ein Kurzbefehl (Umschalten)"
        case .separate: return "Zwei Kurzbefehle (Ein / Aus)"
        }
    }
}

enum WindowLevelMode: String, CaseIterable, Identifiable {
    case background // auf dem Schreibtisch, hinter allen Fenstern (wie ein Desktop-Widget)
    case normal     // wie ein normales Fenster
    case top        // immer im Vordergrund

    var id: String { rawValue }

    var title: String {
        switch self {
        case .background: return "Hintergrund (auf dem Schreibtisch)"
        case .normal: return "Normal (wie ein Fenster)"
        case .top: return "Immer im Vordergrund"
        }
    }
}

/// Alle Einstellungen, persistent in UserDefaults.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    // MARK: Laden
    @Published var automationEnabled: Bool { didSet { d.set(automationEnabled, forKey: "automationEnabled") } }
    /// Beim Herunterfahren, Neustarten oder Abmelden Strom ausschalten.
    @Published var offOnShutdown: Bool { didSet { d.set(offOnShutdown, forKey: "offOnShutdown") } }
    /// Beim Ruhezustand Strom ausschalten (nur oberhalb der unteren Grenze).
    @Published var offOnSleep: Bool { didSet { d.set(offOnSleep, forKey: "offOnSleep") } }
    /// Optionaler eigener Umschalt-Kurzbefehl für Herunterfahren/Neustart/Abmelden (z. B. „MacCharge ausschalten“).
    /// Leer = normale Steckdosen-Steuerung. Wird nur bei Netzbetrieb ausgeführt.
    @Published var shutdownShortcut: String { didSet { d.set(shutdownShortcut, forKey: "shutdownShortcut") } }

    // MARK: HomeKit-Sensor „Mac aktiv“
    @Published var homeKitEnabled: Bool { didSet { d.set(homeKitEnabled, forKey: "homeKitEnabled") } }
    /// Im Ruhezustand „inaktiv“ melden (nach dem Aufwachen wieder „aktiv“).
    @Published var homeKitSleepInactive: Bool { didSet { d.set(homeKitSleepInactive, forKey: "homeKitSleepInactive") } }
    /// Eine gemeinsame HomeKit-Kopplung für alle Benutzer dieses Macs (/Users/Shared/MacCharge).
    @Published var homeKitShared: Bool { didSet { d.set(homeKitShared, forKey: "homeKitShared") } }
    /// URL, die bei „Mac inaktiv“ (Aus/Neustart/Abmelden/Ruhezustand) bzw. „Mac aktiv“ aufgerufen wird.
    @Published var webhookInactive: String { didSet { d.set(webhookInactive, forKey: "webhookInactive") } }
    @Published var webhookActive: String { didSet { d.set(webhookActive, forKey: "webhookActive") } }
    @Published var lowerLimit: Int { didSet { d.set(lowerLimit, forKey: "lowerLimit") } }
    @Published var upperLimit: Int { didSet { d.set(upperLimit, forKey: "upperLimit") } }

    // MARK: Steckdose
    @Published var backend: PlugBackend { didSet { d.set(backend.rawValue, forKey: "backend") } }
    @Published var shortcutMode: ShortcutMode { didSet { d.set(shortcutMode.rawValue, forKey: "shortcutMode") } }
    @Published var shortcutToggle: String { didSet { d.set(shortcutToggle, forKey: "shortcutToggle") } }
    @Published var shortcutOn: String { didSet { d.set(shortcutOn, forKey: "shortcutOn") } }
    @Published var shortcutOff: String { didSet { d.set(shortcutOff, forKey: "shortcutOff") } }
    @Published var refossHost: String { didSet { d.set(refossHost, forKey: "refossHost") } }
    @Published var refossSwitchID: Int { didSet { d.set(refossSwitchID, forKey: "refossSwitchID") } }
    @Published var refossUser: String { didSet { d.set(refossUser, forKey: "refossUser") } }
    @Published var refossPassword: String { didSet { d.set(refossPassword, forKey: "refossPassword") } }

    // MARK: Warnungen (Überlastung)
    /// Ab hier wird die Auslastung orange dargestellt (rot ab dem jeweiligen Warnwert).
    @Published var loadHigh: Double { didSet { d.set(loadHigh, forKey: "loadHigh") } }
    @Published var cpuWarn: Double { didSet { d.set(cpuWarn, forKey: "cpuWarn") } }
    @Published var gpuWarn: Double { didSet { d.set(gpuWarn, forKey: "gpuWarn") } }
    @Published var ramWarn: Double { didSet { d.set(ramWarn, forKey: "ramWarn") } }
    @Published var batteryTempWarn: Double { didSet { d.set(batteryTempWarn, forKey: "batteryTempWarn") } }
    @Published var plugPowerWarn: Double { didSet { d.set(plugPowerWarn, forKey: "plugPowerWarn") } }
    @Published var warnDelay: Double { didSet { d.set(warnDelay, forKey: "warnDelay") } }

    // MARK: Allgemein
    @Published var layout: WidgetLayout { didSet { d.set(layout.rawValue, forKey: "layout") } }
    @Published var launchAtLogin: Bool { didSet { d.set(launchAtLogin, forKey: "launchAtLogin") } }
    @Published var windowLevel: WindowLevelMode { didSet { d.set(windowLevel.rawValue, forKey: "windowLevel") } }
    @Published var showOnAllSpaces: Bool { didSet { d.set(showOnAllSpaces, forKey: "showOnAllSpaces") } }
    @Published var widgetOpacity: Double { didSet { d.set(widgetOpacity, forKey: "widgetOpacity") } }
    /// Separates Power-Widget (Aus / Neustart / Abmelden / Ruhe).
    @Published var showPowerWidget: Bool { didSet { d.set(showPowerWidget, forKey: "showPowerWidget") } }
    /// Power-Widget: zweiter Klick zum Bestätigen.
    @Published var powerConfirm: Bool { didSet { d.set(powerConfirm, forKey: "powerConfirm") } }

    // MARK: Updates
    @Published var autoCheckUpdates: Bool { didSet { d.set(autoCheckUpdates, forKey: "autoCheckUpdates") } }

    private init() {
        d.register(defaults: [
            "automationEnabled": true,
            "offOnShutdown": true,
            "offOnSleep": true,
            "shutdownShortcut": "",
            "homeKitEnabled": true,
            "homeKitSleepInactive": true,
            "homeKitShared": true,
            "webhookInactive": "",
            "webhookActive": "",
            "lowerLimit": 20,
            "upperLimit": 85,
            "backend": PlugBackend.shortcuts.rawValue,
            "shortcutMode": ShortcutMode.toggle.rawValue,
            "shortcutToggle": "MacCharge",
            "shortcutOn": "MacCharge Ein",
            "shortcutOff": "MacCharge Aus",
            "refossHost": "",
            "refossSwitchID": 1,
            "refossUser": "",
            "refossPassword": "",
            "loadHigh": 70.0,
            "cpuWarn": 90.0,
            "gpuWarn": 90.0,
            "ramWarn": 90.0,
            "batteryTempWarn": 45.0,
            "plugPowerWarn": 150.0,
            "warnDelay": 10.0,
            "layout": WidgetLayout.tall.rawValue,
            "launchAtLogin": true,
            "windowLevel": WindowLevelMode.background.rawValue,
            "showOnAllSpaces": true,
            "widgetOpacity": 0.97,
            "showPowerWidget": true,
            "powerConfirm": true,
            "autoCheckUpdates": true,
        ])
        automationEnabled = d.bool(forKey: "automationEnabled")
        offOnShutdown = d.bool(forKey: "offOnShutdown")
        offOnSleep = d.bool(forKey: "offOnSleep")
        shutdownShortcut = d.string(forKey: "shutdownShortcut") ?? ""
        homeKitEnabled = d.bool(forKey: "homeKitEnabled")
        homeKitSleepInactive = d.bool(forKey: "homeKitSleepInactive")
        homeKitShared = d.bool(forKey: "homeKitShared")
        webhookInactive = d.string(forKey: "webhookInactive") ?? ""
        webhookActive = d.string(forKey: "webhookActive") ?? ""
        lowerLimit = d.integer(forKey: "lowerLimit")
        upperLimit = d.integer(forKey: "upperLimit")
        backend = PlugBackend(rawValue: d.string(forKey: "backend") ?? "") ?? .shortcuts
        shortcutMode = ShortcutMode(rawValue: d.string(forKey: "shortcutMode") ?? "") ?? .toggle
        shortcutToggle = d.string(forKey: "shortcutToggle") ?? "MacCharge"
        shortcutOn = d.string(forKey: "shortcutOn") ?? "MacCharge Ein"
        shortcutOff = d.string(forKey: "shortcutOff") ?? "MacCharge Aus"
        refossHost = d.string(forKey: "refossHost") ?? ""
        refossSwitchID = d.integer(forKey: "refossSwitchID")
        refossUser = d.string(forKey: "refossUser") ?? ""
        refossPassword = d.string(forKey: "refossPassword") ?? ""
        loadHigh = d.double(forKey: "loadHigh")
        cpuWarn = d.double(forKey: "cpuWarn")
        gpuWarn = d.double(forKey: "gpuWarn")
        ramWarn = d.double(forKey: "ramWarn")
        batteryTempWarn = d.double(forKey: "batteryTempWarn")
        plugPowerWarn = d.double(forKey: "plugPowerWarn")
        warnDelay = d.double(forKey: "warnDelay")
        layout = WidgetLayout(rawValue: d.string(forKey: "layout") ?? "") ?? .tall
        launchAtLogin = d.bool(forKey: "launchAtLogin")
        windowLevel = WindowLevelMode(rawValue: d.string(forKey: "windowLevel") ?? "") ?? .background
        showOnAllSpaces = d.bool(forKey: "showOnAllSpaces")
        widgetOpacity = d.double(forKey: "widgetOpacity")
        showPowerWidget = d.bool(forKey: "showPowerWidget")
        powerConfirm = d.bool(forKey: "powerConfirm")
        autoCheckUpdates = d.bool(forKey: "autoCheckUpdates")
    }

    /// Sorgt dafür, dass unten < oben mit mindestens 5 % Abstand gilt.
    func normalizeLimits() {
        lowerLimit = min(max(lowerLimit, 5), 90)
        upperLimit = min(max(upperLimit, lowerLimit + 5), 100)
    }
}
