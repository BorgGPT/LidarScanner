import ARKit
import RealityKit
import SwiftUI

struct ExportedFile: Identifiable {
    let id = UUID()
    let url: URL
}

/// Gestisce la sessione ARKit, raccoglie le mesh del LiDAR e lancia l'export.
@MainActor
final class ScanController: NSObject, ObservableObject, ARSessionDelegate {
    let arView = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)

    @Published var isScanning = false
    @Published var showMesh = true { didSet { updateDebugOptions() } }
    @Published var anchorCount = 0
    @Published var vertexCount = 0
    @Published var trackingMessage = ""
    @Published var isExporting = false
    @Published var exportedFile: ExportedFile?
    @Published var errorMessage: String?

    private var meshAnchors: [UUID: ARMeshAnchor] = [:]

    static var isSupported: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }

    override init() {
        super.init()
        arView.session.delegate = self // delegateQueue nil = main queue
        arView.renderOptions.insert(.disableMotionBlur)
        updateDebugOptions()
    }

    private func makeConfiguration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        config.sceneReconstruction = .mesh
        config.environmentTexturing = .none
        return config
    }

    private func updateDebugOptions() {
        if showMesh {
            arView.debugOptions.insert(.showSceneUnderstanding)
        } else {
            arView.debugOptions.remove(.showSceneUnderstanding)
        }
    }

    // MARK: - Comandi

    func start() {
        guard Self.isSupported else { return }
        arView.session.run(makeConfiguration())
        isScanning = true
    }

    func pause() {
        arView.session.pause()
        isScanning = false
    }

    func toggleScanning() {
        isScanning ? pause() : start()
    }

    func reset() {
        meshAnchors.removeAll()
        refreshStats()
        arView.session.run(makeConfiguration(), options: [.resetTracking, .removeExistingAnchors])
        isScanning = true
    }

    func export(format: ExportFormat) {
        let anchors = Array(meshAnchors.values)
        guard !anchors.isEmpty else {
            errorMessage = "Nessuna mesh da esportare: scansiona prima qualcosa."
            return
        }
        isExporting = true
        Task.detached(priority: .userInitiated) {
            do {
                let url = try MeshExporter.export(anchors: anchors, format: format)
                await MainActor.run {
                    self.isExporting = false
                    self.exportedFile = ExportedFile(url: url)
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    self.errorMessage = "Export fallito: \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - Statistiche

    private func ingest(_ anchors: [ARMeshAnchor]) {
        for anchor in anchors {
            meshAnchors[anchor.identifier] = anchor
        }
        refreshStats()
    }

    private func remove(_ ids: [UUID]) {
        for id in ids { meshAnchors.removeValue(forKey: id) }
        refreshStats()
    }

    private func refreshStats() {
        anchorCount = meshAnchors.count
        vertexCount = meshAnchors.values.reduce(0) { $0 + $1.geometry.vertices.count }
    }

    private func updateTracking(_ state: ARCamera.TrackingState) {
        switch state {
        case .normal:
            trackingMessage = ""
        case .notAvailable:
            trackingMessage = "Tracking non disponibile"
        case .limited(let reason):
            switch reason {
            case .excessiveMotion: trackingMessage = "Muoviti più lentamente"
            case .insufficientFeatures: trackingMessage = "Poco dettaglio: inquadra zone con più texture"
            case .initializing: trackingMessage = "Inizializzazione…"
            case .relocalizing: trackingMessage = "Rilocalizzazione…"
            @unknown default: trackingMessage = "Tracking limitato"
            }
        }
    }

    // MARK: - ARSessionDelegate (chiamato sulla main queue)

    nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        let meshes = anchors.compactMap { $0 as? ARMeshAnchor }
        guard !meshes.isEmpty else { return }
        MainActor.assumeIsolated { self.ingest(meshes) }
    }

    nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        let meshes = anchors.compactMap { $0 as? ARMeshAnchor }
        guard !meshes.isEmpty else { return }
        MainActor.assumeIsolated { self.ingest(meshes) }
    }

    nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        let ids = anchors.compactMap { ($0 as? ARMeshAnchor)?.identifier }
        guard !ids.isEmpty else { return }
        MainActor.assumeIsolated { self.remove(ids) }
    }

    nonisolated func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        let state = camera.trackingState
        MainActor.assumeIsolated { self.updateTracking(state) }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        MainActor.assumeIsolated {
            self.isScanning = false
            self.errorMessage = message
        }
    }
}
