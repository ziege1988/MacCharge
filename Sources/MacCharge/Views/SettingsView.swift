import SwiftUI
import AppKit

struct SettingsView: View {
    @EnvironmentObject var updater: UpdateManager
    /// Start-Tab; MACCHARGE_TEST_SETTINGS_TAB nur für automatisierte Screenshots.
    @State private var tab = ProcessInfo.processInfo.environment["MACCHARGE_TEST_SETTINGS_TAB"] ?? "laden"

    var body: some View {
        TabView(selection: $tab) {
            ChargingSettings().tabItem { Label("Laden", systemImage: "battery.75") }.tag("laden")
            PlugSettings().tabItem { Label("Steckdose", systemImage: "powerplug") }.tag("steckdose")
            HomeKitSettings().tabItem { Label("HomeKit", systemImage: "homekit") }.tag("homekit")
            WarningSettings().tabItem { Label("Warnungen", systemImage: "exclamationmark.triangle") }.tag("warnungen")
            GeneralSettings().tabItem { Label("Allgemein", systemImage: "gearshape") }.tag("allgemein")
            UpdateSettings().tabItem {
                Label(updater.updateAvailable ? "Update ●" : "Updates", systemImage: "arrow.down.circle")
            }.tag("updates")
        }
        .padding(16)
        .frame(width: 600, height: 500)
    }
}

// MARK: - Laden

private struct ChargingSettings: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var charger: ChargeController

    var body: some View {
        Form {
            Section {
                Toggle("Ladeautomatik aktiv", isOn: $settings.automationEnabled)
                LabeledContent("Laden AUS bei") {
                    Stepper("\(settings.upperLimit) %", value: $settings.upperLimit, in: (settings.lowerLimit + 5)...100, step: 5)
                }
                Slider(value: Binding(get: { Double(settings.upperLimit) },
                                      set: { settings.upperLimit = max(Int($0), settings.lowerLimit + 5) }),
                       in: 50...100, step: 1)
                LabeledContent("Laden EIN bei") {
                    Stepper("\(settings.lowerLimit) %", value: $settings.lowerLimit, in: 5...(settings.upperLimit - 5), step: 5)
                }
                Slider(value: Binding(get: { Double(settings.lowerLimit) },
                                      set: { settings.lowerLimit = min(Int($0), settings.upperLimit - 5) }),
                       in: 5...60, step: 1)
            } header: {
                Text("Ladegrenzen")
            } footer: {
                Text("Erreicht der Akku die obere Grenze, wird die Steckdose ausgeschaltet. Fällt er auf die untere Grenze, wird sie wieder eingeschaltet. Dazwischen wird nicht geschaltet. Empfehlung für die Akkulebensdauer: 20–80 %.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Beim Herunterfahren, Neustart und Abmelden Strom ausschalten", isOn: $settings.offOnShutdown)
                Toggle("Im Ruhezustand Strom ausschalten", isOn: $settings.offOnSleep)
                TextField("Eigener Kurzbefehl beim Ausschalten (optional)", text: $settings.shutdownShortcut,
                          prompt: Text("z. B. MacCharge ausschalten"))
                    .help("Wird bei Aus/Neustart/Abmelden statt des normalen Kurzbefehls ausgeführt – nur wenn gerade Netzbetrieb läuft, da er die Steckdose umschaltet.")
                Button("Abschalten wie beim Herunterfahren testen") {
                    Task { await charger.switchOffForPowerEvent(reason: "Test Herunterfahren", timeout: 20, shutdown: true) }
                }
                .help("Führt genau den Abschaltweg aus, der beim Herunterfahren läuft – ohne den Mac auszuschalten.")
            } header: {
                Text("Herunterfahren & Ruhezustand")
            } footer: {
                Text("Läuft gerade Netzbetrieb, schaltet MacCharge die Steckdose ab, bevor der Mac ausgeht bzw. einschläft – so lädt er nicht unkontrolliert weiter. Im Ruhezustand nur, wenn der Akku über der unteren Grenze liegt. Nach dem Aufwachen bzw. nächsten Start prüft die Automatik sofort neu.\n\nEigener Kurzbefehl: Ist ein Name eingetragen, führt MacCharge beim Ausschalten, Neustart und Abmelden diesen Kurzbefehl aus (statt des normalen) – aber nur bei Netzbetrieb, weil er die Steckdose umschaltet. Ideal, um zusätzlich ein Signal für eine Home-Automation zu setzen (z. B. Licht später aus). Der Ruhezustand und die 20/85-%-Automatik nutzen weiterhin den normalen Kurzbefehl.")
                    .foregroundStyle(.secondary)
            }
            Section("Aktionen") {
                HStack {
                    Button("Jetzt prüfen & schalten") { Task { await charger.evaluate() } }
                    Button("Einmalig auf 100 % laden") { charger.startFullChargeOnce() }
                }
                Text("Manuelles Ein/Aus im Widget pausiert die Automatik für \(Int(ChargeController.manualHoldMinutes)) Minuten.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Steckdose

private struct PlugSettings: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var charger: ChargeController
    @State private var testResult = ""
    @State private var testing = false

    var body: some View {
        Form {
            Section("Verbindung") {
                Picker("Steuerung über", selection: $settings.backend) {
                    ForEach(PlugBackend.allCases) { Text($0.title).tag($0) }
                }
            }
            switch settings.backend {
            case .shortcuts:
                Section {
                    Picker("Art", selection: $settings.shortcutMode) {
                        ForEach(ShortcutMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.radioGroup)
                    if settings.shortcutMode == .toggle {
                        TextField("Name des Kurzbefehls", text: $settings.shortcutToggle)
                    } else {
                        TextField("Kurzbefehl „Einschalten“", text: $settings.shortcutOn)
                        TextField("Kurzbefehl „Ausschalten“", text: $settings.shortcutOff)
                    }
                } header: {
                    Text("Apple Home (HomeKit)")
                } footer: {
                    Text(settings.shortcutMode == .toggle
                         ? "Ein Kurzbefehl mit der Aktion „Zuhause steuern“ → Steckdose → Umschalten. MacCharge erkennt am Netzteil des Macs, ob gerade Strom fließt, und führt den Kurzbefehl nur aus, wenn wirklich umgeschaltet werden muss. Wichtig: Das Ladekabel muss dauerhaft im Mac stecken."
                         : "Zwei Kurzbefehle mit der Aktion „Zuhause steuern“, die die Steckdose ein- bzw. ausschalten. Etwas robuster als Umschalten, da der Zielzustand eindeutig ist.")
                        .foregroundStyle(.secondary)
                }
            case .refossLocal:
                Section {
                    TextField("IP-Adresse (z. B. 192.168.178.50)", text: $settings.refossHost)
                    Stepper("Kanal (switch-ID): \(settings.refossSwitchID)", value: $settings.refossSwitchID, in: 0...8)
                    TextField("Benutzer (optional)", text: $settings.refossUser)
                    SecureField("Passwort (optional)", text: $settings.refossPassword)
                } header: {
                    Text("Refoss Open API")
                } footer: {
                    Text("Nur für Refoss-Geräte mit „Open API“ (z. B. P11S). Lokale Steuerung im WLAN, liefert zusätzlich die Leistungsaufnahme in Watt. Tipp: Gib der Steckdose im Router eine feste IP.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Test") {
                HStack {
                    Button(testing ? "Teste …" : "Verbindung testen") {
                        testing = true
                        Task {
                            testResult = await charger.testConnection()
                            testing = false
                        }
                    }
                    .disabled(testing)
                    Button("Strom EIN") { charger.manualSwitch(true) }
                    Button("Strom AUS") { charger.manualSwitch(false) }
                }
                if !testResult.isEmpty {
                    Text(testResult).font(.callout)
                        .foregroundStyle(testResult.hasPrefix("‼️") ? Color.red : Color.primary)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Warnungen

private struct WarningSettings: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        Form {
            Section {
                threshold("Hoch (orange) ab", value: $settings.loadHigh, range: 30...95, unit: "%")
                threshold("CPU kritisch (rot) ab", value: $settings.cpuWarn, range: 50...100, unit: "%")
                threshold("GPU kritisch (rot) ab", value: $settings.gpuWarn, range: 50...100, unit: "%")
                threshold("RAM kritisch (rot) ab", value: $settings.ramWarn, range: 50...100, unit: "%")
                threshold("Akkutemperatur", value: $settings.batteryTempWarn, range: 30...60, unit: "°C")
                threshold("Leistung Steckdose", value: $settings.plugPowerWarn, range: 30...3500, unit: "W", step: 10)
                threshold("Verzögerung", value: $settings.warnDelay, range: 0...60, unit: "s")
            } header: {
                Text("Schwellwerte für ‼️-Warnungen")
            } footer: {
                Text("Balken: grün = normal, orange = hoch, rot = kritisch. Bleibt ein Wert länger als die Verzögerung im roten Bereich, färbt sich die ganze Kachel rot und zeigt ‼️. Akku: unter 40 % orange, unter 20 % rot, ab 15 % blinkt „LADEN“.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func threshold(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, unit: String, step: Double = 1) -> some View {
        LabeledContent(title) {
            HStack {
                Slider(value: value, in: range, step: step).frame(width: 200)
                Text("\(Int(value.wrappedValue)) \(unit)").monospacedDigit().frame(width: 64, alignment: .trailing)
            }
        }
    }
}

// MARK: - Allgemein

private struct GeneralSettings: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        Form {
            Section {
                Picker("Darstellung", selection: $settings.layout) {
                    ForEach(WidgetLayout.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
            } header: {
                Text("Darstellung")
            } footer: {
                Text("„Leiste“ ist flach und breit (\(Int(WidgetLayout.bar.size.width)) × \(Int(WidgetLayout.bar.size.height)) pt) – ideal oben auf einem zweiten Bildschirm. Jede Darstellung merkt sich ihre eigene Position. Schnell wechseln: Rechtsklick auf das Widget.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Power-Widget anzeigen (Aus / Neustart / Abmelden / Ruhe)", isOn: $settings.showPowerWidget)
                Toggle("Zum Ausführen zweimal klicken (Schutz vor Versehen)", isOn: $settings.powerConfirm)
            } header: {
                Text("Power-Widget")
            } footer: {
                Text("Eigenes, frei verschiebbares Mini-Widget. Bei Aus, Neustart und Abmelden wird zuerst die Steckdose abgeschaltet (bei Netzbetrieb) und erst danach der Mac-Befehl ausgeführt. Beim ersten Mal fragt macOS, ob MacCharge „System Events“ steuern darf – bitte erlauben.")
                    .foregroundStyle(.secondary)
            }
            Section("Start & Fenster") {
                Toggle("Beim Anmelden automatisch starten", isOn: $settings.launchAtLogin)
                Picker("Ebene", selection: $settings.windowLevel) {
                    ForEach(WindowLevelMode.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Auf allen Schreibtischen (Spaces) anzeigen", isOn: $settings.showOnAllSpaces)
                LabeledContent("Deckkraft") {
                    Slider(value: $settings.widgetOpacity, in: 0.5...1.0).frame(width: 220)
                }
            }
            Section {
                HStack {
                    Button("Protokoll anzeigen") { NSWorkspace.shared.open(Log.fileURL) }
                    Button("Letzte Einträge kopieren") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Log.tail(), forType: .string)
                    }
                }
            } header: {
                Text("Protokoll")
            } footer: {
                Text("Alle Schaltvorgänge, Kurzbefehl-Aufrufe sowie Herunterfahren/Ruhezustand werden in /Users/Shared/MacCharge/MacCharge.log festgehalten – gemeinsam für alle Benutzer dieses Macs, mit Benutzername in jeder Zeile.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Text("Das Widget lässt sich mit der Maus frei auf jeden angeschlossenen Bildschirm ziehen. Die Position wird gespeichert und beim nächsten Start wiederhergestellt. Rechtsklick auf das Widget oder das Menüleisten-Symbol öffnet weitere Optionen.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Updates

private struct UpdateSettings: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var updater: UpdateManager

    var body: some View {
        Form {
            Section("Version") {
                LabeledContent("Installiert", value: "\(AppInfo.version) (\(AppInfo.build))")
                if let latest = updater.latest {
                    LabeledContent("Neueste", value: latest.version)
                }
                if let last = updater.lastCheck {
                    LabeledContent("Zuletzt geprüft", value: last.formatted(date: .abbreviated, time: .shortened))
                }
                Toggle("Automatisch nach Updates suchen", isOn: $settings.autoCheckUpdates)
            }
            Section("Status") {
                stateView
                HStack {
                    Button("Jetzt suchen") { Task { await updater.check() } }
                        .disabled(isBusy)
                    if updater.updateAvailable {
                        Button("Jetzt aktualisieren & neu starten") { Task { await updater.installUpdate() } }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accentDim)
                            .disabled(isBusy)
                    }
                }
            }
            if updater.updateAvailable, let notes = updater.latest?.body, !notes.isEmpty {
                Section("Neuerungen in \(updater.latest?.version ?? "")") {
                    ScrollView {
                        Text(notes).font(.callout).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                    .frame(maxHeight: 120)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var isBusy: Bool {
        switch updater.state {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    @ViewBuilder private var stateView: some View {
        switch updater.state {
        case .idle: Text("Noch nicht geprüft").foregroundStyle(.secondary)
        case .checking: HStack { ProgressView().controlSize(.small); Text("Suche nach Updates …") }
        case .upToDate: Text("✅ MacCharge ist aktuell.")
        case .available: Text("⬆️ Version \(updater.latest?.version ?? "") ist verfügbar.").bold()
        case .downloading(let p): ProgressView("Lade herunter …", value: p)
        case .installing: HStack { ProgressView().controlSize(.small); Text("Installiere – MacCharge startet gleich neu …") }
        case .failed(let msg): Text("‼️ \(msg)").foregroundStyle(.red)
        }
    }
}

// MARK: - HomeKit

private struct HomeKitSettings: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var homeKit: HomeKitSensor
    @State private var confirmReset = false
    @State private var webhookResult = ""

    var body: some View {
        Form {
            Section {
                Toggle("HomeKit-Sensor „Mac aktiv“ bereitstellen", isOn: $settings.homeKitEnabled)
                Toggle("Im Ruhezustand „inaktiv“ melden", isOn: $settings.homeKitSleepInactive)
                Toggle("Eine Kopplung für alle Benutzer dieses Macs", isOn: $settings.homeKitShared)
                    .disabled(!settings.homeKitEnabled)
                    .help("Alle Benutzerkonten teilen sich dasselbe HomeKit-Gerät – es muss nur einmal gekoppelt werden.")
            } header: {
                Text("Sensor")
            } footer: {
                Text("MacCharge erscheint in HomeKit als Belegungssensor „Mac aktiv“: belegt, solange MacCharge läuft – nicht belegt nur beim Ausschalten (gemeldet, bevor der Mac ausgeht) sowie optional im Ruhezustand. Abmelden und Neustart ändern den Status nicht. Ideal als Auslöser in Controller für HomeKit (z. B. Licht 1 Minute später aus).")
                    .foregroundStyle(.secondary)
            }

            Section {
                TextField("Bei „Mac inaktiv“ aufrufen", text: $settings.webhookInactive,
                          prompt: Text("Trigger-URL, z. B. aus Controller für HomeKit"))
                HStack {
                    Spacer()
                    Button("Testen") { Task { webhookResult = await PresenceWebhook.call(settings.webhookInactive, label: "Test inaktiv") } }
                        .disabled(settings.webhookInactive.isEmpty)
                }
                TextField("Bei „Mac aktiv“ aufrufen (optional)", text: $settings.webhookActive)
                HStack {
                    Spacer()
                    Button("Testen") { Task { webhookResult = await PresenceWebhook.call(settings.webhookActive, label: "Test aktiv") } }
                        .disabled(settings.webhookActive.isEmpty)
                }
                if !webhookResult.isEmpty {
                    Text(webhookResult).font(.callout)
                        .foregroundStyle(webhookResult.hasPrefix("‼️") ? Color.red : Color.primary)
                }
            } header: {
                Text("Webhook / Trigger-URL")
            } footer: {
                Text("Wird zusätzlich zum HomeKit-Sensor aufgerufen – beim Ausschalten und ggf. Ruhezustand („inaktiv“) bzw. beim Start und Aufwachen („aktiv“). Ideal für die Trigger-URL eines Controller-Workflows: Der Workflow startet dann direkt, ohne dass der Hub die Sensoränderung erkennen muss.")
                    .foregroundStyle(.secondary)
            }

            if settings.homeKitEnabled {
                Section("Status") {
                    if !homeKit.isSessionActive {
                        Text("Dieser Benutzer ist gerade nicht aktiv – der Sensor wird vom aktiven Benutzer bereitgestellt.")
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("Sensor", value: homeKit.isActive ? "Mac aktiv (belegt)" : "Mac inaktiv")
                    LabeledContent("Kopplung", value: homeKit.isPaired
                                   ? "Gekoppelt (\(homeKit.controllers) Gerät\(homeKit.controllers == 1 ? "" : "e"))"
                                   : "Noch nicht hinzugefügt")
                    LabeledContent("Verbunden", value: "\(homeKit.connected)")
                    LabeledContent("Im Netzwerk sichtbar", value: homeKit.isAdvertised ? "Ja" : "Nein")
                    if homeKit.isRunning && !homeKit.isAdvertised {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("‼️ MacCharge ist im Netzwerk nicht sichtbar – die Home-App kann den Sensor dann nicht finden.")
                                .foregroundStyle(.red)
                            Text("Bitte unter Systemeinstellungen → Datenschutz & Sicherheit → Lokales Netzwerk „MacCharge“ aktivieren und MacCharge neu starten.")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Einstellungen „Lokales Netzwerk“ öffnen") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                    }
                }

                if !homeKit.isPaired {
                    Section {
                        HStack(alignment: .center, spacing: 20) {
                            if let qr = homeKit.qrImage {
                                Image(nsImage: qr)
                                    .interpolation(.none)
                                    .resizable()
                                    .frame(width: 140, height: 140)
                                    .padding(6)
                                    .background(Color.white)
                                    .cornerRadius(8)
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Setup-Code").font(.caption).foregroundStyle(.secondary)
                                Text(homeKit.setupCode)
                                    .font(.system(size: 26, weight: .semibold, design: .monospaced))
                                    .textSelection(.enabled)
                                Text("Home-App → + → Gerät hinzufügen → QR-Code scannen oder „Weitere Optionen“ → „MacCharge“ wählen und den Code eingeben.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } header: {
                        Text("Zu HomeKit hinzufügen")
                    }
                }

                Section {
                    Button("Kopplung zurücksetzen …", role: .destructive) { confirmReset = true }
                } footer: {
                    Text("Entfernt alle Kopplungen und erzeugt einen neuen Code. Danach das alte Gerät „Mac“ auch in der Home-App löschen und neu hinzufügen.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .alert("Kopplung zurücksetzen?", isPresented: $confirmReset) {
            Button("Zurücksetzen", role: .destructive) { homeKit.resetPairing() }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Automationen, die den Sensor „Mac aktiv“ verwenden, müssen danach neu eingerichtet werden.")
        }
    }
}
