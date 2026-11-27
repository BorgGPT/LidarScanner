import Foundation
import SwiftUI

/// Percorsi e nomi dei file dell'archivio. Tutto sta in Documents (visibile in File → Sul mio iPhone → LiDAR Scan):
/// - Documents/Oggetti/*.usdz
/// - Documents/Ambienti/*.usdz
/// - file sciolti in Documents (scansioni LiDAR delle versioni vecchie) → "Vecchie scansioni"
enum ScanFiles {
    static var documents: URL {
        (try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
    }

    static func folder(for kind: CaptureKind) throws -> URL {
        let url = documents.appendingPathComponent(kind.folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Nuovo file per una cattura appena finita, es. "Oggetto 2026-11-27 21.50.33.usdz".
    static func newModelURL(for kind: CaptureKind) throws -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = "\(kind.title) \(formatter.string(from: Date())).usdz"
        return try folder(for: kind).appendingPathComponent(name)
    }

    /// Le versioni 0.2 e 0.3 salvavano gli oggetti come Documents/Oggetto_*.usdz: li sposta in Oggetti.
    static func migrateOldObjects() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil),
              let target = try? folder(for: .oggetto) else { return }
        for file in files where file.pathExtension.lowercased() == "usdz"
            && file.lastPathComponent.hasPrefix("Oggetto_") {
            let destination = target.appendingPathComponent(file.lastPathComponent)
            if !fm.fileExists(atPath: destination.path) {
                try? fm.moveItem(at: file, to: destination)
            }
        }
    }
}

struct ScanItem: Identifiable, Hashable {
    enum Category: String, CaseIterable {
        case oggetti = "Oggetti"
        case ambienti = "Ambienti"
        case vecchie = "Vecchie scansioni LiDAR"
    }

    let url: URL
    let category: Category
    let date: Date
    let size: Int64

    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }
    var isUSDZ: Bool { url.pathExtension.lowercased() == "usdz" }
}

/// Elenco delle scansioni salvate.
@MainActor
final class ScanStore: ObservableObject {
    @Published private(set) var items: [ScanItem] = []

    func reload() {
        ScanFiles.migrateOldObjects()
        var result: [ScanItem] = []
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]

        func collect(_ folder: URL, group: ScanItem.Category, extensions: Set<String>) {
            guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return }
            for file in files where extensions.contains(file.pathExtension.lowercased()) {
                let values = try? file.resourceValues(forKeys: Set(keys))
                guard values?.isRegularFile ?? true else { continue }
                result.append(ScanItem(url: file, category: group,
                                       date: values?.contentModificationDate ?? .distantPast,
                                       size: Int64(values?.fileSize ?? 0)))
            }
        }

        if let objects = try? ScanFiles.folder(for: .oggetto) {
            collect(objects, group: .oggetti, extensions: ["usdz"])
        }
        if let areas = try? ScanFiles.folder(for: .ambiente) {
            collect(areas, group: .ambienti, extensions: ["usdz"])
        }
        collect(ScanFiles.documents, group: .vecchie, extensions: ["obj", "ply", "usdz"])

        items = result.sorted { $0.date > $1.date }
    }

    func items(in group: ScanItem.Category) -> [ScanItem] {
        items.filter { $0.category == group }
    }

    func delete(_ item: ScanItem) {
        try? FileManager.default.removeItem(at: item.url)
        reload()
    }

    /// Rinomina tenendo l'estensione; restituisce un messaggio d'errore o nil.
    func rename(_ item: ScanItem, to newName: String) -> String? {
        let cleaned = newName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: ".")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "Il nome non può essere vuoto." }
        let destination = item.url.deletingLastPathComponent()
            .appendingPathComponent(cleaned)
            .appendingPathExtension(item.url.pathExtension)
        if destination == item.url { return nil }
        if FileManager.default.fileExists(atPath: destination.path) {
            return "Esiste già un file con questo nome."
        }
        do {
            try FileManager.default.moveItem(at: item.url, to: destination)
        } catch {
            return "Impossibile rinominare: \(error.localizedDescription)"
        }
        reload()
        return nil
    }
}
