import AppKit
import SwiftUI

/// Findet auswerfbare Laufwerke (externe Platten, USB-Sticks, SD-Karten, Disk-Images) – Netzlaufwerke/NAS nie
/// und wirft alle mit einem Klick aus.
@MainActor
final class DriveEjector: ObservableObject {
    struct Volume: Identifiable, Equatable {
        let url: URL
        let name: String
        let isNetwork: Bool
        var id: URL { url }
    }

    @Published private(set) var volumes: [Volume] = []
    @Published private(set) var isEjecting = false
    /// Kurze Rückmeldung nach dem Auswerfen (verschwindet nach einigen Sekunden).
    @Published private(set) var message: String?
    @Published private(set) var messageIsError = false

    private var observers: [NSObjectProtocol] = []

    init() {
        refresh()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            })
        }
    }

    func refresh() {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsEjectableKey, .volumeIsRemovableKey,
                                      .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsRootFileSystemKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                         options: [.skipHiddenVolumes]) ?? []
        volumes = urls.compactMap { url in
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            if v.volumeIsRootFileSystem == true { return nil }
            // Systemvolumes (Preboot, Recovery, …) liegen nicht unter /Volumes
            guard url.path.hasPrefix("/Volumes/") else { return nil }
            // Netzlaufwerke (NAS: SMB, AFP, NFS, WebDAV …) werden NIE ausgeworfen oder mitgezählt
            if v.volumeIsLocal == false || Self.isNetworkFileSystem(url) { return nil }
            let external = v.volumeIsEjectable == true || v.volumeIsRemovable == true || v.volumeIsInternal == false
            guard external else { return nil }
            return Volume(url: url, name: v.volumeName ?? url.lastPathComponent, isNetwork: false)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Wirft alle gefundenen Laufwerke aus. Gibt an, ob alle erfolgreich ausgeworfen wurden.
    @discardableResult
    func ejectAll() async -> Bool {
        refresh()
        guard !volumes.isEmpty, !isEjecting else {
            show(volumes.isEmpty ? "Keine Laufwerke zum Auswerfen" : "Wird bereits ausgeworfen …", error: false)
            return volumes.isEmpty
        }
        isEjecting = true
        let targets = volumes
        Log.info("Laufwerke auswerfen: \(targets.map(\.name).joined(separator: ", "))")

        // Wie der Finder: „diskutil eject“ (ganze Platte bzw. Disk-Image), Netzlaufwerke „diskutil unmount“.
        var failed: [(String, String)] = []
        for volume in targets {
            guard FileManager.default.fileExists(atPath: volume.url.path) else { continue } // schon mit ausgeworfen
            guard !volume.isNetwork else { continue }   // Sicherheitsnetz: Netzlaufwerke nie auswerfen
            let error = await Self.diskutil(["eject", volume.url.path])
            if let error, FileManager.default.fileExists(atPath: volume.url.path) {
                failed.append((volume.name, error))
                Log.info("Auswerfen fehlgeschlagen: „\(volume.name)“ – \(error)")
            } else {
                Log.info("Ausgeworfen: „\(volume.name)“")
            }
        }

        isEjecting = false
        refresh()
        if failed.isEmpty {
            show(targets.count == 1 ? "„\(targets[0].name)“ ausgeworfen ✓" : "\(targets.count) Laufwerke ausgeworfen ✓", error: false)
            return true
        }
        let names = failed.map { "„\($0.0)“" }.joined(separator: ", ")
        show("\(names) wird noch verwendet ‼️", error: true)
        return false
    }

    /// Zusätzliche Absicherung über den Dateisystemtyp (falls macOS ein Netzlaufwerk nicht als „nicht lokal“ meldet).
    private static func isNetworkFileSystem(_ url: URL) -> Bool {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return false }
        let type = withUnsafeBytes(of: &info.f_fstypename) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }.lowercased()
        return ["smbfs", "afpfs", "nfs", "webdav", "cifs", "ftp", "cddafs_net"].contains(type)
            || (info.f_flags & UInt32(MNT_LOCAL)) == 0
    }

    /// Führt diskutil aus; gibt nil bei Erfolg, sonst die Fehlermeldung zurück.
    private static func diskutil(_ args: [String]) async -> String? {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
            process.arguments = args
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.terminationHandler = { p in
                let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                continuation.resume(returning: p.terminationStatus == 0 ? nil : (output.isEmpty ? "Fehler \(p.terminationStatus)" : output))
            }
            do { try process.run() } catch { continuation.resume(returning: error.localizedDescription) }
        }
    }

    private func show(_ text: String, error: Bool) {
        message = text
        messageIsError = error
        let shown = text
        DispatchQueue.main.asyncAfter(deadline: .now() + (error ? 6 : 3)) { [weak self] in
            if self?.message == shown { self?.message = nil }
        }
    }

    var helpText: String {
        volumes.isEmpty ? "Keine externen Laufwerke angeschlossen"
                        : "Auswerfen: " + volumes.map(\.name).joined(separator: ", ")
    }
}

/// Auswerfen-Knopf im Power-Widget (links neben „Aus“).
struct EjectButton: View {
    @EnvironmentObject var ejector: DriveEjector
    @State private var hover = false

    var body: some View {
        let count = ejector.volumes.count
        Button {
            Log.info("Auswerfen geklickt (\(ejector.volumes.count) Laufwerk(e))")
            Task { await ejector.ejectAll() }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: "eject.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .overlay(alignment: .topTrailing) {
                        if count > 0 {
                            Text("\(count)")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 3.5).padding(.vertical, 1)
                                .background(Capsule().fill(Theme.accent))
                                .offset(x: 9, y: -6)
                        }
                    }
                Text("Auswerfen")
                    .font(.system(size: 9, weight: .semibold))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(count > 0 ? Theme.textPrimary : Theme.textSecondary.opacity(0.6))
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Theme.card.opacity(hover && count > 0 ? 1 : 0.85))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(hover && count > 0 ? Color.white.opacity(0.18) : Theme.stroke)
            )
        }
        .buttonStyle(.plain)
        .disabled(count == 0 || ejector.isEjecting)
        .onHover { hover = $0 }
        .help(ejector.helpText)
    }
}
