import SwiftUI
import RealityKit

/// Cattura fotografica con ObjectCaptureSession e ricostruzione sul telefono con PhotogrammetrySession.
/// - Oggetto: rilevamento con riquadro intorno all'oggetto, l'oggetto viene separato dal resto.
/// - Ambiente: "area mode" di iOS 18 (si salta il rilevamento), per superfici e zone senza girarci intorno.
/// Il risultato è un USDZ con texture salvato nell'archivio.
///
/// Lo stato della sessione viene letto a intervalli (poll) invece che osservato,
/// così non dipende da come ObjectCaptureSession pubblica le sue proprietà.
@MainActor
final class ObjectCaptureController: ObservableObject {
    enum Step: Equatable {
        case idle, starting, ready, detecting, capturing, finishing, reconstructing, done, failed
    }

    let kind: CaptureKind

    @Published private(set) var session: ObjectCaptureSession?
    @Published private(set) var step: Step = .idle
    @Published private(set) var shots = 0
    @Published private(set) var maxShots = 0
    @Published private(set) var scanPassCompleted = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var modelURL: URL?
    @Published private(set) var torchOn = false
    @Published private(set) var canShoot = false
    /// Giri completati (per la guida a schermo) e se l'oggetto è già stato capovolto.
    @Published private(set) var completedPasses = 0
    @Published private(set) var flipped = false
    @Published private(set) var feedbackMessages: [String] = []
    @Published var errorMessage: String?

    static var isSupported: Bool {
        ObjectCaptureSession.isSupported && PhotogrammetrySession.isSupported
    }

    /// Durante questi passaggi non si può uscire dalla schermata.
    var isBusy: Bool {
        step == .finishing || step == .reconstructing
    }

    /// Passaggi in cui la camera è accesa (e il flash ha senso).
    var cameraActive: Bool {
        step == .starting || step == .ready || step == .detecting || step == .capturing
    }

    private var workDir: URL?
    private var pollTask: Task<Void, Never>?
    private var reconstructionTask: Task<Void, Never>?

    private var imagesDir: URL? { workDir?.appendingPathComponent("Immagini", isDirectory: true) }
    private var checkpointDir: URL? { workDir?.appendingPathComponent("Checkpoint", isDirectory: true) }

    init(kind: CaptureKind) {
        self.kind = kind
    }

    // MARK: - Cattura

    func start() {
        guard session == nil, step != .reconstructing else { return }
        cleanup()
        modelURL = nil
        progress = 0
        shots = 0
        maxShots = 0
        scanPassCompleted = false
        completedPasses = 0
        flipped = false
        errorMessage = nil

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("Cattura-\(UUID().uuidString)", isDirectory: true)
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

    /// Oggetto: rileva l'oggetto e mostra il riquadro. Ambiente: parte subito la cattura (area mode).
    func primaryAction() {
        switch kind {
        case .oggetto: _ = session?.startDetecting()
        case .ambiente: session?.startCapturing()
        }
    }

    /// Scatto manuale in più (solo durante la cattura, quando la sessione è pronta a riceverlo).
    func shoot() {
        guard let session, session.canRequestImageCapture else { return }
        session.requestImageCapture()
    }

    func resetDetection() { session?.resetDetection() }
    func startCapturing() { session?.startCapturing() }
    func newScanPass() {
        guard let session else { return }
        session.beginNewScanPass()
        completedPasses += 1
    }

    func newScanPassAfterFlip() {
        guard let session else { return }
        session.beginNewScanPassAfterFlip()
        completedPasses += 1
        flipped = true
    }

    func finish() {
        setTorch(false)
        session?.finish()
    }

    func cancel() {
        setTorch(false)
        pollTask?.cancel()
        pollTask = nil
        reconstructionTask?.cancel()
        reconstructionTask = nil
        session?.cancel()
        session = nil
        step = .idle
        cleanup()
    }

    // MARK: - Flash

    func toggleTorch() {
        setTorch(!torchOn)
        if torchOn != Torch.isOn {
            torchOn = Torch.isOn
            if !torchOn { errorMessage = "Non è stato possibile accendere il flash." }
        }
    }

    private func setTorch(_ on: Bool) {
        torchOn = on
        Torch.set(on)
    }

    /// La sessione di cattura può spegnere il flash quando riconfigura la camera: lo riaccende.
    private func keepTorch() {
        if torchOn && cameraActive && !Torch.isOn {
            Torch.set(true)
        }
    }

    // MARK: - Stato della sessione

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
        update(\.canShoot, current.canRequestImageCapture)
        update(\.feedbackMessages, Self.messages(for: current.feedback))

        switch current.state {
        case .initializing: update(\.step, .starting)
        case .ready: update(\.step, .ready)
        case .detecting: update(\.step, .detecting)
        case .capturing: update(\.step, .capturing)
        case .finishing: update(\.step, .finishing)
        case .completed:
            pollTask?.cancel()
            pollTask = nil
            setTorch(false)
            session = nil // la sessione di cattura va rilasciata prima della ricostruzione
            reconstruct()
        case .failed(let error):
            pollTask?.cancel()
            pollTask = nil
            setTorch(false)
            session = nil
            fail("Cattura non riuscita: \(error.localizedDescription)")
        @unknown default:
            break
        }
        keepTorch()
    }

    /// Avvisi della sessione di Apple in italiano, i più importanti prima.
    private static func messages(for feedback: Set<ObjectCaptureSession.Feedback>) -> [String] {
        let ordered: [(ObjectCaptureSession.Feedback, String)] = [
            (.environmentTooDark, "Troppo buio: la cattura è ferma, aggiungi luce o accendi il flash"),
            (.movingTooFast, "Troppo veloce: rallenta"),
            (.objectTooClose, "Troppo vicino: allontanati"),
            (.objectTooFar, "Troppo lontano: avvicinati"),
            (.outOfFieldOfView, "Inquadratura persa: torna sulla zona"),
            (.environmentLowLight, "Poca luce: la qualità può peggiorare"),
            (.objectNotDetected, "Oggetto non rilevato: sistema il riquadro a mano"),
            (.objectNotFlippable, "Meglio non capovolgerlo: fai giri ad altezze diverse"),
            (.overCapturing, "Raggiunto il massimo di foto: premi Fine"),
        ]
        return ordered.filter { feedback.contains($0.0) }.map { $0.1 }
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
            output = try ScanFiles.newModelURL(for: kind)
        } catch {
            fail("Impossibile creare il file: \(error.localizedDescription)")
            return
        }
        step = .reconstructing
        progress = 0
        let isObject = kind == .oggetto

        reconstructionTask = Task { [weak self] in
            do {
                var configuration = PhotogrammetrySession.Configuration()
                configuration.checkpointDirectory = checkpoint
                configuration.isObjectMaskingEnabled = isObject // negli ambienti si tiene tutto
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

    private func fail(_ message: String) {
        setTorch(false)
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
