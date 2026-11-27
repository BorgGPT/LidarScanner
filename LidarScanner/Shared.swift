import AVFoundation
import SwiftUI
import UIKit

/// Tipo di cattura scelto dal menu.
enum CaptureKind: String, Identifiable, CaseIterable {
    case oggetto
    case ambiente

    var id: String { rawValue }

    var title: String {
        switch self {
        case .oggetto: return "Oggetto"
        case .ambiente: return "Ambiente"
        }
    }

    /// Cartella dell'archivio (dentro Documents, visibile anche in File).
    var folderName: String {
        switch self {
        case .oggetto: return "Oggetti"
        case .ambiente: return "Ambienti"
        }
    }

    var systemImage: String {
        switch self {
        case .oggetto: return "cube"
        case .ambiente: return "square.3.layers.3d"
        }
    }
}

/// File da passare al foglio di condivisione.
struct ExportedFile: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Flash posteriore usato come torcia durante la cattura.
enum Torch {
    private static var device: AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    static var isAvailable: Bool { device?.hasTorch ?? false }

    /// Restituisce false se non è stato possibile cambiarlo.
    @discardableResult
    static func set(_ on: Bool) -> Bool {
        guard let device, device.hasTorch else { return false }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if on {
                try device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
            } else {
                device.torchMode = .off
            }
            return true
        } catch {
            return false
        }
    }

    static var isOn: Bool { device?.torchMode == .on }
}
