import SwiftUI
import RealityKit
import QuickLook

/// Schermata di cattura (Oggetto o Ambiente), aperta a tutto schermo dal menu.
struct CaptureScreen: View {
    @StateObject private var model: ObjectCaptureController
    @Environment(\.dismiss) private var dismiss
    @State private var exported: ExportedFile?
    @State private var previewURL: URL?
    @State private var working: String?

    init(kind: CaptureKind) {
        _model = StateObject(wrappedValue: ObjectCaptureController(kind: kind))
    }

    var body: some View {
        ZStack {
            if let session = model.session {
                ObjectCaptureView(session: session)
                    .hideObjectReticle(model.kind == .ambiente)
                    .ignoresSafeArea()
            } else {
                Color.black.ignoresSafeArea()
            }

            VStack(spacing: 12) {
                topBar
                if !hint.isEmpty {
                    Text(hint)
                        .font(.footnote.bold())
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                if model.step == .capturing {
                    passGuide
                }
                if model.cameraActive {
                    ForEach(model.feedbackMessages, id: \.self) { message in
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote.bold())
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.yellow.opacity(0.9), in: Capsule())
                    }
                }
                Spacer()
                controls
                    .padding()
                    .frame(maxWidth: .infinity)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
            .padding()

            if let working {
                ProgressView(working)
                    .padding()
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            if model.step == .idle { model.start() }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            if model.step != .done && model.step != .reconstructing { model.cancel() }
        }
        .sheet(item: $exported) { file in
            ShareSheet(items: [file.url])
        }
        .quickLookPreview($previewURL)
        .alert("Attenzione", isPresented: Binding(
            get: { model.errorMessage != nil && model.step != .failed },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    // MARK: - Barra in alto

    private var topBar: some View {
        HStack {
            Button {
                model.cancel()
                dismiss()
            } label: {
                Label("Menu", systemImage: "chevron.left")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .disabled(model.isBusy)

            Spacer()

            Text(model.kind.title)
                .font(.headline)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())

            Spacer()

            Button {
                model.toggleTorch()
            } label: {
                Image(systemName: model.torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                    .font(.title3)
                    .frame(width: 44, height: 36)
                    .background(model.torchOn ? AnyShapeStyle(.yellow.opacity(0.8)) : AnyShapeStyle(.ultraThinMaterial),
                                in: Capsule())
            }
            .disabled(!model.cameraActive || !Torch.isAvailable)
            .accessibilityLabel(model.torchOn ? "Spegni flash" : "Accendi flash")
        }
    }

    private var hint: String {
        switch model.step {
        case .starting: return "Avvio della camera…"
        case .ready:
            return model.kind == .oggetto
                ? "Inquadra l'oggetto al centro, a 30–100 cm"
                : "Inquadra la zona da catturare"
        case .detecting: return "Sistema il riquadro intorno all'oggetto"
        case .capturing:
            if model.scanPassCompleted {
                if let next = nextStep { return "Giro completato. Prossimo: \(next.title.lowercased())" }
                return "Giri completati: puoi premere Fine"
            }
            let step = currentStep
            return "Giro \(model.completedPasses + 1) · \(step.title): \(step.detail)"
        case .finishing: return "Salvataggio delle foto…"
        case .reconstructing: return "Tieni l'app aperta durante la ricostruzione"
        case .done: return "Salvato nell'archivio"
        case .failed, .idle: return ""
        }
    }

    // MARK: - Comandi

    @ViewBuilder
    private var controls: some View {
        switch model.step {
        case .idle:
            wideButton("Inizia", systemImage: "camera.viewfinder", prominent: true) { model.start() }

        case .starting, .finishing:
            ProgressView()

        case .ready:
            wideButton(model.kind == .oggetto ? "Rileva oggetto" : "Avvia cattura",
                       systemImage: model.kind == .oggetto ? "viewfinder" : "record.circle",
                       prominent: true) { model.primaryAction() }

        case .detecting:
            HStack(spacing: 12) {
                wideButton("Rifai", systemImage: "arrow.counterclockwise") { model.resetDetection() }
                wideButton("Avvia cattura", systemImage: "record.circle", prominent: true) { model.startCapturing() }
            }

        case .capturing:
            if model.scanPassCompleted {
                // Il passo consigliato dalla guida è il pulsante in evidenza.
                let next = nextStep
                VStack(spacing: 10) {
                    if model.kind == .oggetto && !model.flipped {
                        wideButton("Capovolgi e continua", systemImage: "arrow.triangle.2.circlepath",
                                   prominent: next?.isFlip == true) {
                            model.newScanPassAfterFlip()
                        }
                    }
                    HStack(spacing: 12) {
                        wideButton(next.map { "Giro \($0.title.lowercased())" } ?? "Altro giro",
                                   systemImage: "arrow.clockwise",
                                   prominent: next != nil && next?.isFlip == false) { model.newScanPass() }
                        wideButton("Fine", systemImage: "checkmark", prominent: next == nil) { model.finish() }
                    }
                }
            } else {
                HStack(spacing: 12) {
                    wideButton("Scatta", systemImage: "camera.fill") { model.shoot() }
                        .disabled(!model.canShoot)
                    wideButton("Fine", systemImage: "checkmark") { model.finish() }
                        .disabled(model.shots < 10)
                }
            }

        case .reconstructing:
            VStack(spacing: 8) {
                ProgressView(value: model.progress)
                Text("Ricostruzione del modello: \(Int(model.progress * 100))%")
                    .font(.footnote.monospacedDigit())
            }

        case .done:
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    wideButton("Anteprima", systemImage: "cube") { previewURL = model.modelURL }
                    exportMenu
                }
                wideButton("Nuova cattura", systemImage: "plus") { model.start() }
            }

        case .failed:
            VStack(spacing: 10) {
                Text(model.errorMessage ?? "Errore")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                wideButton("Riprova", systemImage: "arrow.counterclockwise", prominent: true) { model.start() }
            }
        }
    }

    private var exportMenu: some View {
        Menu {
            ForEach(ExportOption.allCases) { option in
                Button { export(option) } label: { Label(option.title, systemImage: option.systemImage) }
            }
        } label: {
            Label("Esporta", systemImage: "square.and.arrow.up")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(working != nil)
    }

    private func export(_ option: ExportOption) {
        guard let url = model.modelURL else { return }
        let closeBottom = model.kind == .oggetto
        working = option.workingMessage
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try option.makeFile(from: url, closeBottom: closeBottom) }
            }.value
            working = nil
            switch result {
            case .success(let file): exported = ExportedFile(url: file)
            case .failure(let error): model.errorMessage = "Esportazione non riuscita: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Guida ai giri

    private struct PassStep {
        let title: String
        let detail: String
        var isFlip = false
    }

    private enum StepStatus { case done, current, todo }

    /// Giri consigliati: tre altezze e, per gli oggetti, un giro con l'oggetto capovolto.
    private var plan: [PassStep] {
        let isObject = model.kind == .oggetto
        var steps = [
            PassStep(title: "Basso", detail: isObject ? "telefono poco sopra il tavolo" : "telefono basso, inquadra la parte inferiore"),
            PassStep(title: "A metà", detail: "telefono a metà altezza"),
            PassStep(title: "Alto", detail: isObject ? "telefono sopra, inclinato verso l'oggetto" : "telefono alto, inquadra dall'alto"),
        ]
        if isObject {
            steps.append(PassStep(title: "Capovolto", detail: "oggetto girato, un giro basso", isFlip: true))
        }
        return steps
    }

    private var flipIndex: Int? { plan.firstIndex { $0.isFlip } }

    private var currentStep: PassStep {
        let steps = plan
        if model.flipped, let flipIndex { return steps[flipIndex] }
        return steps[min(model.completedPasses, steps.count - 1)]
    }

    /// Passo consigliato dopo il giro appena completato (nil = si può finire).
    private var nextStep: PassStep? {
        if model.flipped { return nil }
        let steps = plan
        let finished = model.completedPasses + 1
        return finished < steps.count ? steps[finished] : nil
    }

    private func status(of index: Int) -> StepStatus {
        if model.flipped, let flipIndex {
            if index == flipIndex { return model.scanPassCompleted ? .done : .current }
            return index < model.completedPasses - 1 ? .done : .todo   // giri fatti prima di capovolgere
        }
        let finished = model.completedPasses + (model.scanPassCompleted ? 1 : 0)
        if index < finished { return .done }
        if index == finished && !model.scanPassCompleted { return .current }
        return .todo
    }

    private var passGuide: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(Array(plan.enumerated()), id: \.offset) { index, step in
                    let state = status(of: index)
                    Label(step.title, systemImage: state == .done ? "checkmark.circle.fill"
                          : state == .current ? "circle.inset.filled" : "circle")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(state == .current ? AnyShapeStyle(Color.accentColor.opacity(0.85))
                                                      : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
                        .opacity(state == .todo ? 0.6 : 1)
                }
            }
            if model.maxShots > 0 {
                ProgressView(value: Double(min(model.shots, model.maxShots)), total: Double(model.maxShots))
                Text("Foto \(model.shots) di \(model.maxShots)")
                    .font(.caption.monospacedDigit())
            } else {
                Text("Foto \(model.shots)")
                    .font(.caption.monospacedDigit())
            }
        }
        .padding(10)
        .frame(maxWidth: 360)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func wideButton(_ title: String, systemImage: String, prominent: Bool = false,
                            action: @escaping () -> Void) -> some View {
        if prominent {
            Button(action: action) {
                Label(title, systemImage: systemImage).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        } else {
            Button(action: action) {
                Label(title, systemImage: systemImage).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }
}
