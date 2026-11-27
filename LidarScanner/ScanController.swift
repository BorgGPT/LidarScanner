import ARKit
import RealityKit
import SwiftUI

/// Messaggio per l'utente sullo stato del tracking (vuoto se tutto va bene).
func trackingText(for state: ARCamera.TrackingState) -> String {
    switch state {
    case .normal:
        return ""
    case .notAvailable:
        return "Tracking non disponibile"
    case .limited(let reason):
        switch reason {
        case .excessiveMotion: return "Muoviti più lentamente"
        case .insufficientFeatures: return "Poco dettaglio: inquadra zone con più texture"
        case .initializing: return "Inizializzazione…"
        case .relocalizing: return "Rilocalizzazione…"
        @unknown default: return "Tracking limitato"
        }
    }
}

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

    // Fotogrammi per i colori della mesh
    private var keyframes: [ColorKeyframe] = []
    private var lastKeyframeTransform: simd_float4x4?
    private var lastKeyframeTime: TimeInterval = 0
    private static let maxKeyframes = 200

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
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth) // serve per capire se un punto è coperto
        }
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
        keyframes.removeAll()
        lastKeyframeTransform = nil
        lastKeyframeTime = 0
        refreshStats()
        arView.session.run(makeConfiguration(), options: [.resetTracking, .removeExistingAnchors])
        isScanning = true
    }

    func export(format: ExportFormat) {
        let anchors = Array(meshAnchors.values)
        let frames = keyframes
        guard !anchors.isEmpty else {
            errorMessage = "Nessuna mesh da esportare: scansiona prima qualcosa."
            return
        }
        isExporting = true
        Task.detached(priority: .userInitiated) {
            do {
                let url = try MeshExporter.export(anchors: anchors, keyframes: frames, format: format)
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

    // MARK: - Fotogrammi per i colori

    /// Tiene un fotogramma ogni volta che la camera si è spostata o girata abbastanza.
    private func considerKeyframe(_ frame: ARFrame) {
        guard isScanning else { return }
        guard case .normal = frame.camera.trackingState else { return }
        guard frame.timestamp - lastKeyframeTime > 0.3 else { return }

        let transform = frame.camera.transform
        if let last = lastKeyframeTransform {
            let position = SIMD3(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
            let lastPosition = SIMD3(last.columns.3.x, last.columns.3.y, last.columns.3.z)
            let forward = simd_normalize(SIMD3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z))
            let lastForward = simd_normalize(SIMD3(last.columns.2.x, last.columns.2.y, last.columns.2.z))
            let moved = simd_distance(position, lastPosition)
            let angle = acos(min(1, max(-1, simd_dot(forward, lastForward))))
            guard moved > 0.15 || angle > 0.2 else { return } // 15 cm o circa 11°
        }

        guard let keyframe = ColorSampler.makeKeyframe(from: frame) else { return }
        keyframes.append(keyframe)
        if keyframes.count > Self.maxKeyframes {
            // dimezza tenendo fotogrammi distribuiti su tutta la scansione
            keyframes = keyframes.enumerated().filter { $0.offset % 2 == 0 }.map { $0.element }
        }
        lastKeyframeTransform = transform
        lastKeyframeTime = frame.timestamp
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
        trackingMessage = trackingText(for: state)
    }

    // MARK: - ARSessionDelegate (chiamato sulla main queue)

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        MainActor.assumeIsolated { self.considerKeyframe(frame) }
    }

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
