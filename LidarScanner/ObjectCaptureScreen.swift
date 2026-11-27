import SwiftUI
import RealityKit
import QuickLook

/// Schermata della modalità "Oggetto".
struct ObjectCaptureScreen: View {
    @ObservedObject var model: ObjectCaptureController
    @State private var exported: ExportedFile?
    @State private var previewURL: URL?

    var body: some View {
        ZStack {
            if let session = model.session {
                ObjectCaptureView(session: session)
                    .ignoresSafeArea()
            } else {
                Color.black.ignoresSafeArea()
            }

            VStack {
                Spacer().frame(height: 52) // spazio per il selettore di modalità
                if !hint.isEmpty {
                    Text(hint)
                        .font(.footnote.bold())
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                Spacer()
                controls
                    .padding()
                    .frame(maxWidth: .infinity)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
            .padding()
        }
        .onAppear {
            if model.step == .idle { model.start() }
        }
        .onDisappear {
            if model.step != .done && model.step != .reconstructing && model.step != .failed {
                model.cancel()
            }
        }
        .sheet(item: $exported) { file in
            ShareSheet(items: [file.url])
        }
        .quickLookPreview($previewURL)
    }

    private var hint: String {
        switch model.step {
        case .starting: return "Avvio della camera…"
        case .ready: return "Inquadra l'oggetto al centro, a 30–100 cm"
        case .detecting: return "Sistema il riquadro intorno all'oggetto"
        case .capturing:
            if model.scanPassCompleted { return "Giro completato" }
            let total = model.maxShots > 0 ? " / \(model.maxShots)" : ""
            return "Giraci intorno lentamente · Foto \(model.shots)\(total)"
        case .finishing: return "Salvataggio delle foto…"
        case .reconstructing: return "Tieni l'app aperta durante la ricostruzione"
        case .done: return "Modello pronto"
        case .failed, .idle: return ""
        }
    }

    @ViewBuilder
    private var controls: some View {
        switch model.step {
        case .idle:
            wideButton("Inizia", systemImage: "camera.viewfinder", prominent: true) { model.start() }

        case .starting, .finishing:
            ProgressView()

        case .ready:
            HStack(spacing: 12) {
                wideButton("Annulla", systemImage: "xmark") { model.cancel() }
                wideButton("Rileva oggetto", systemImage: "viewfinder", prominent: true) { model.startDetecting() }
            }

        case .detecting:
            HStack(spacing: 12) {
                wideButton("Rifai", systemImage: "arrow.counterclockwise") { model.resetDetection() }
                wideButton("Avvia cattura", systemImage: "record.circle", prominent: true) { model.startCapturing() }
            }

        case .capturing:
            if model.scanPassCompleted {
                VStack(spacing: 10) {
                    wideButton("Capovolgi e continua", systemImage: "arrow.triangle.2.circlepath", prominent: true) {
                        model.newScanPassAfterFlip()
                    }
                    HStack(spacing: 12) {
                        wideButton("Altro giro", systemImage: "arrow.clockwise") { model.newScanPass() }
                        wideButton("Fine", systemImage: "checkmark") { model.finish() }
                    }
                }
            } else {
                HStack(spacing: 12) {
                    wideButton("Annulla", systemImage: "xmark") { model.cancel() }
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
            HStack(spacing: 12) {
                wideButton("Anteprima", systemImage: "cube") { previewURL = model.modelURL }
                wideButton("Esporta", systemImage: "square.and.arrow.up", prominent: true) {
                    if let url = model.modelURL { exported = ExportedFile(url: url) }
                }
                wideButton("Nuovo", systemImage: "plus") { model.start() }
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
