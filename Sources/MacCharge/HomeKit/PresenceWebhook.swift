import AppKit

/// Ruft bei „Mac aktiv“ / „Mac inaktiv“ eine frei wählbare URL auf – z. B. die Trigger-URL
/// eines Controller-für-HomeKit-Workflows. Unabhängig davon, ob ein Hub Sensoränderungen erkennt.
enum PresenceWebhook {
    /// Gibt eine kurze Ergebnisbeschreibung zurück (für Protokoll und Testknopf).
    @discardableResult
    static func call(_ raw: String, label: String, timeout: TimeInterval = 8) async -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else {
            Log.info("Webhook (\(label)): ungültige URL")
            return "‼️ Ungültige URL"
        }
        let started = Date()

        // Eigene App-Schemata (z. B. controller://…) über macOS öffnen
        guard scheme == "http" || scheme == "https" else {
            let opened = await MainActor.run { NSWorkspace.shared.open(url) }
            let result = opened ? "✅ geöffnet (\(scheme)://)" : "‼️ konnte nicht geöffnet werden"
            Log.info("Webhook (\(label)): \(result)")
            return result
        }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let ok = (200..<300).contains(code)
            let result = String(format: "%@ HTTP %d (%.1f s) – %@", ok ? "✅" : "‼️", code,
                                Date().timeIntervalSince(started), url.host ?? "")
            Log.info("Webhook (\(label)): \(result)")
            return result
        } catch {
            Log.info("Webhook (\(label)): Fehler \(error.localizedDescription) – \(url.host ?? "")")
            return "‼️ \(error.localizedDescription)"
        }
    }
}
