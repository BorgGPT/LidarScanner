import Foundation

/// Formati di esportazione di un modello USDZ, usati dal menu "Esporta" in Archivio e a fine cattura.
enum ExportOption: String, CaseIterable, Identifiable {
    case usdz
    case obj
    case objEnhanced
    case stlPrint
    case stlOriginal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .usdz: return "USDZ (con texture)"
        case .obj: return "OBJ + texture (zip)"
        case .objEnhanced: return "OBJ + texture più nitida (zip)"
        case .stlPrint: return "STL per stampa 3D (chiuso)"
        case .stlOriginal: return "STL originale"
        }
    }

    var systemImage: String {
        switch self {
        case .usdz: return "cube"
        case .obj: return "doc.zipper"
        case .objEnhanced: return "sparkles"
        case .stlPrint: return "printer"
        case .stlOriginal: return "square.stack.3d.up"
        }
    }

    /// Messaggio mostrato durante la preparazione (nil = istantaneo).
    var workingMessage: String? {
        switch self {
        case .usdz: return nil
        case .obj: return "Conversione in OBJ…"
        case .objEnhanced: return "Miglioramento della texture… può volerci qualche minuto"
        case .stlPrint: return "Chiusura della mesh per la stampa…"
        case .stlOriginal: return "Conversione in STL…"
        }
    }

    /// Prepara il file da condividere. Bloccante: chiamarla fuori dal thread principale.
    /// `closeBottom`: per gli oggetti appoggiati su un piano chiude il fondo aperto.
    func makeFile(from usdz: URL, closeBottom: Bool) throws -> URL {
        switch self {
        case .usdz: return usdz
        case .obj: return try ModelConverter.exportOBJZip(from: usdz)
        case .objEnhanced: return try ModelConverter.exportOBJZip(from: usdz, enhanceTexture: true)
        case .stlPrint: return try MeshRepair.exportPrintableSTL(from: usdz, closeBottom: closeBottom)
        case .stlOriginal: return try MeshRepair.exportOriginalSTL(from: usdz)
        }
    }
}
