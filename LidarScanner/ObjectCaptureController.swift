import SwiftUI
import RealityKit

/// Modalità "Oggetto": cattura guidata con ObjectCaptureSession e ricostruzione sul telefono
/// con PhotogrammetrySession. Il risultato è un USDZ con texture.
///
/// Lo stato della sessione viene letto a intervalli (poll) invece che osservato,
/// così non dipende da come ObjectCaptureSession pubblica le sue proprietà.
@MainActor
final class ObjectCaptureController: ObservableObject {
    enum Step: Equatable {
        case idle, starting, ready, detecting, capturing, finishing, reconstructing, done, failed
    }

    @Published private(set) var session: ObjectCaptureSession?
    @Published private(set) var step: Step = .idle
    @Published private(set) var shots = 0
    @Published private(set) var maxShots = 0
    @Published private(set) var scanPassCompleted = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var modelURL: URL?
    @Published var errorMessage: String?

    static var isSupported: Bool {
        ObjectCaptureSession.isSupported && PhotogrammetrySession.isSupported
    }

    /// Durante questi passaggi non si può cambiare modalità.
    var isBusy: Bool {
        step == .capturing || step == .finishing || step == .reconstructing
    }

    private var workDir: URL?
    private var pollTask: Task<Void, Never>?
    private var reconstructionTask: Task<Void, Never>?

    private var imagesDir: URL? { workDir?.appendingPathComponent("Immagini", isDirectory: true) }
    private var checkpointDir: URL? { workDir?.appendingPathComponent("Checkpoint", isDirectory: true) }

    // MARK: - Cattura

    func start() {
        guard session == nil, step != .reconstructing else { return }
        cleanup()
        modelURL = nil
        progress = 0
        shots = 0
        maxShots = 0
        scanPassCompleted = false
        errorMessage = nil

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("Oggetto-\(UUID().uuidString)", isDirectory: true)
        workDir = base
        guard let images = imagesDir, let checkpoint = checkpointDir else { return }
        do {
            try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: checkpoint, withIntermediateDirectories: true)
        } catch {
            fail("Impossibile preparare le cartelle: \(error.localizedDescription)")
            return
        }

        var configuration = ObjectCaptureSession.Configuration()
        configuration.checkpointDirectory = checkpoint

        let newSession = ObjectCaptureSession()
        try? newSession.start(imagesDirectory: images, configuration: configuration)
        session = newSession
        step = .starting
        startPolling()
    }

    func startDetecting() { _ = session?.startDetecting() }
    func resetDetection() { session?.resetDetection() }
    func startCapturing() { session?.startCapturing() }
    func newScanPass() { session?.beginNewScanPass() }
    func newScanPassAfterFlip() { session?.beginNewScanPassAfterFlip() }
    func finish() { session?.finish() }

    func cancel() {
        pollTask?.cancel()
        pollTask = nil
        reconstructionTask?.cancel()
        reconstructionTask = nil
        session?.cancel()
        session = nil
        step = .idle
        cleanup()
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.poll()
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    private func poll() {
        guard let current = session else { return }
        update(\.shots, current.numberOfShotsTaken)
        update(\.maxShots, current.maximumNumberOfInputImages)
        update(\.scanPassCompleted, current.userCompletedScanPass)

        switch current.state {
        case .initializing: update(\.step, .starting)
        case .ready: update(\.step, .ready)
        case .detecting: update(\.step, .detecting)
        case .capturing: update(\.step, .capturing)
        case .finishing: update(\.step, .finishing)
        case .completed:
            pollTask?.cancel()
            pollTask = nil
            session = nil // la sessione di cattura va rilasciata prima della ricostruzione
            reconstruct()
        case .failed(let error):
            pollTask?.cancel()
            pollTask = nil
            session = nil
            fail("Cattura non riuscita: \(error.localizedDescription)")
        @unknown default:
            break
        }
    }

    /// Assegna solo se il valore cambia, per non ridisegnare la vista a ogni lettura.
    private func update<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<ObjectCaptureController, T>, _ value: T) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    // MARK: - Ricostruzione

    private func reconstruct() {
        guard let images = imagesDir, let checkpoint = checkpointDir else {
            fail("Cartella delle foto non trovata.")
            return
        }
        let output: URL
        do {
            output = try Self.makeOutputURL()
        } catch {
            fail("Impossibile creare il file: \(error.localizedDescription)")
            return
        }
        step = .reconstructing
        progress = 0

        reconstructionTask = Task { [weak self] in
            do {
                var configuration = PhotogrammetrySession.Configuration()
                configuration.checkpointDirectory = checkpoint
                let photogrammetry = try PhotogrammetrySession(input: images, configuration: configuration)
                try photogrammetry.process(requests: [.modelFile(url: output)])

                outputs: for try await event in photogrammetry.outputs {
                    switch event {
                    case .requestProgress(_, let fraction):
                        self?.progress = fraction
                    case .requestError(_, let error):
                        throw error
                    case .processingCancelled:
                        return
                    case .processingComplete:
                        break outputs
                    default:
                        break
                    }
                }

                guard let self else { return }
                guard FileManager.default.fileExists(atPath: output.path) else {
                    self.fail("La ricostruzione non ha prodotto nessun file.")
                    return
                }
                self.progress = 1
                self.modelURL = output
                self.step = .done
                self.cleanup()
            } catch {
                if Task.isCancelled { return }
                self?.fail("Ricostruzione non riuscita: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - File

    private static func makeOutputURL() throws -> URL {
        let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return docs.appendingPathComponent("Oggetto_\(formatter.string(from: Date())).usdz")
    }

    private func fail(_ message: String) {
        step = .failed
        errorMessage = message
        session = nil
        cleanup()
    }

    /// Cancella le foto e i checkpoint temporanei.
    private func cleanup() {
        if let dir = workDir {
            try? FileManager.default.removeItem(at: dir)
        }
        workDir = nil
    }
}
