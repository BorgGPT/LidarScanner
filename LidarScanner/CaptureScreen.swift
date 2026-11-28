import SwiftUI
import RealityKit
import QuickLook

/// Schermata di cattura (Oggetto o Ambiente), aperta a tutto schermo dal menu.
struct CaptureScreen: View {
    @StateObject private var model: ObjectCaptureController
    @Environment(\.dismiss) private var dismiss
    @State private var exported: ExportedFile?
    @State private var previewURL: URL?
    @State private var converting = false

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

            if converting {
                ProgressView("Conversione in OBJ…")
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
            if model.scanPassCompleted { return "Giro completato" }
            let total = model.maxShots > 0 ? " / \(model.maxShots)" : ""
            let tip = model.kind == .oggetto ? "Giraci intorno lentamente" : "Muoviti lentamente lungo la zona"
            return "\(tip) · Foto \(model.shots)\(total)"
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
                VStack(spacing: 10) {
                    if model.kind == .oggetto {
                        wideButton("Capovolgi e continua", systemImage: "arrow.triangle.2.circlepath", prominent: true) {
                            model.newScanPassAfterFlip()
                        }
                    }
                    HStack(spacing: 12) {
                        wideButton("Altro giro", systemImage: "arrow.clockwise") { model.newScanPass() }
                        wideButton("Fine", systemImage: "checkmark", prominent: model.kind == .ambiente) { model.finish() }
                    }
                }
            } else {
                HStack(spacing: 12) {
                    wideButton("Scatta", systemImage: "camera.fill") { model.shoot() }
                        .disabled(!model.canShoot)
                    wideButton("Fine", systemImage: "checkmark", prominent: true) { model.finish() }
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
            Button("USDZ (con texture)") {
                if let url = model.modelURL { exported = ExportedFile(url: url) }
            }
            Button("OBJ + texture (zip)") { convertToOBJ() }
        } label: {
            Label("Esporta", systemImage: "square.and.arrow.up")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(converting)
    }

    private func convertToOBJ() {
        guard let url = model.modelURL else { return }
        converting = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try ModelConverter.exportOBJZip(from: url) }
            }.value
            converting = false
            switch result {
            case .success(let zip): exported = ExportedFile(url: zip)
            case .failure(let error): model.errorMessage = "Conversione non riuscita: \(error.localizedDescription)"
            }
        }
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
