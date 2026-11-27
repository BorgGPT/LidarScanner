import SwiftUI
import RealityKit
import UIKit

enum ScanMode: String, CaseIterable, Identifiable {
    case ambiente = "Ambiente"
    case hd = "HD"
    case oggetto = "Oggetto"
    var id: String { rawValue }
}

struct ContentView: View {
    @StateObject private var scan = ScanController()
    @StateObject private var fusion = FusionController()
    @StateObject private var objectCapture = ObjectCaptureController()
    @State private var mode: ScanMode = .ambiente

    var body: some View {
        if ScanController.isSupported {
            ZStack(alignment: .top) {
                switch mode {
                case .ambiente:
                    RoomScanView(scan: scan)
                case .hd:
                    if FusionController.isSupported {
                        FusionScanView(fusion: fusion)
                    } else {
                        unsupported("Questo dispositivo non fornisce la profondità del LiDAR.")
                    }
                case .oggetto:
                    if ObjectCaptureController.isSupported {
                        ObjectCaptureScreen(model: objectCapture)
                    } else {
                        unsupported("Questo dispositivo non supporta la cattura di oggetti.")
                    }
                }

                Picker("Modalità", selection: Binding(
                    get: { mode },
                    set: { newMode in
                        // ferma subito la sessione AR della modalità che si lascia:
                        // la camera è una sola
                        if newMode != .ambiente { scan.pause() }
                        if newMode != .hd { fusion.pause() }
                        mode = newMode
                    }
                )) {
                    ForEach(ScanMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 280)
                .padding(4)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 4)
                .disabled(objectCapture.isBusy || fusion.isExporting)
            }
            .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        } else {
            unsupported("Questo dispositivo non ha il LiDAR.")
        }
    }

    private func unsupported(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle)
            Text(message).multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Modalità "Ambiente": mesh del LiDAR con colori, export OBJ/PLY.
struct RoomScanView: View {
    @ObservedObject var scan: ScanController
    @State private var format: ExportFormat = .obj

    var body: some View {
        ZStack {
            ARViewContainer(arView: scan.arView)
                .ignoresSafeArea()

            VStack {
                Spacer().frame(height: 52) // spazio per il selettore di modalità
                statusPanel
                Spacer()
                controls
            }
            .padding()

            if scan.isExporting {
                ProgressView("Esportazione…")
                    .padding()
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .onAppear { scan.start() }
        .onDisappear { scan.pause() } // la camera serve alla modalità Oggetto
        .sheet(item: $scan.exportedFile) { file in
            ShareSheet(items: [file.url])
        }
        .alert("Errore", isPresented: Binding(
            get: { scan.errorMessage != nil },
            set: { if !$0 { scan.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(scan.errorMessage ?? "")
        }
    }

    private var statusPanel: some View {
        VStack(spacing: 4) {
            Text("Blocchi: \(scan.anchorCount) · Vertici: \(scan.vertexCount.formatted())")
                .font(.footnote.monospacedDigit())
            if !scan.trackingMessage.isEmpty {
                Text(scan.trackingMessage)
                    .font(.footnote.bold())
                    .foregroundStyle(.yellow)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private var controls: some View {
        VStack(spacing: 12) {
            HStack {
                Toggle("Mostra mesh", isOn: $scan.showMesh)
                    .toggleStyle(.button)
                Spacer()
                Picker("Formato", selection: $format) {
                    ForEach(ExportFormat.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 140)
            }

            HStack(spacing: 12) {
                Button {
                    scan.reset()
                } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    scan.toggleScanning()
                } label: {
                    Label(scan.isScanning ? "Pausa" : "Riprendi",
                          systemImage: scan.isScanning ? "pause.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    scan.pause()
                    scan.export(format: format)
                } label: {
                    Label("Esporta", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(scan.anchorCount == 0 || scan.isExporting)
            }
        }
        .padding()
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct ARViewContainer: UIViewRepresentable {
    let arView: ARView
    func makeUIView(context: Context) -> ARView { arView }
    func updateUIView(_ uiView: ARView, context: Context) {}
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
