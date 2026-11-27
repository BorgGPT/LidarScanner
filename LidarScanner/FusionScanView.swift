import SwiftUI

/// Modalità "HD": mesh costruita sulla GPU dalla profondità del LiDAR, con colori, export OBJ/PLY.
struct FusionScanView: View {
    @ObservedObject var fusion: FusionController
    @State private var format: ExportFormat = .obj

    var body: some View {
        ZStack {
            FusionViewContainer(arView: fusion.arView, meshView: fusion.meshView)
                .ignoresSafeArea()

            VStack {
                Spacer().frame(height: 52) // spazio per il selettore di modalità
                statusPanel
                Spacer()
                controls
            }
            .padding()

            if fusion.isExporting {
                ProgressView("Esportazione…")
                    .padding()
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .onAppear { fusion.start() }
        .onDisappear { fusion.pause() } // la camera serve alle altre modalità
        .sheet(item: $fusion.exportedFile) { file in
            ShareSheet(items: [file.url])
        }
        .alert("Errore", isPresented: Binding(
            get: { fusion.errorMessage != nil },
            set: { if !$0 { fusion.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(fusion.errorMessage ?? "")
        }
    }

    private var statusPanel: some View {
        VStack(spacing: 4) {
            Text("Blocchi: \(fusion.blockCount.formatted()) · Triangoli: \(fusion.triangleCount.formatted())")
                .font(.footnote.monospacedDigit())
            if fusion.memoryFull {
                Text("Memoria piena: esporta o fai Reset")
                    .font(.footnote.bold())
                    .foregroundStyle(.red)
            } else if !fusion.trackingMessage.isEmpty {
                Text(fusion.trackingMessage)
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
                Toggle("Mostra mesh", isOn: $fusion.showMesh)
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
                    fusion.reset()
                } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    fusion.toggleScanning()
                } label: {
                    Label(fusion.isScanning ? "Pausa" : "Riprendi",
                          systemImage: fusion.isScanning ? "pause.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    fusion.pause()
                    fusion.export(format: format)
                } label: {
                    Label("Esporta", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(fusion.triangleCount == 0 || fusion.isExporting)
            }
        }
        .padding()
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}
