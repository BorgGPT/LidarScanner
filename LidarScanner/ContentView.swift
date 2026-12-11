import SwiftUI

/// Menu iniziale: la camera si accende solo dopo aver scelto cosa fare.
struct ContentView: View {
    @StateObject private var store = ScanStore()
    @State private var capture: CaptureKind?
    @State private var showArchive = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Spacer()
                Image(systemName: "cube.transparent")
                    .font(.system(size: 64))
                    .foregroundStyle(.tint)
                Text("Borg does 3D")
                    .font(.largeTitle.bold())
                Text("Modelli 3D con texture, ricostruiti sull'iPhone")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Spacer()

                if ObjectCaptureController.isSupported {
                    menuButton(.oggetto, subtitle: "Un oggetto su un piano: ci giri intorno, anche sotto")
                    menuButton(.ambiente, subtitle: "Una zona o una superficie: scrivania, angolo, parete")
                } else {
                    Label("Questo iPhone non supporta la cattura 3D.", systemImage: "exclamationmark.triangle")
                        .padding()
                }

                Button {
                    showArchive = true
                } label: {
                    menuLabel(title: "Archivio", subtitle: "\(store.items.count) scansioni salvate",
                              systemImage: "tray.full")
                }
                .buttonStyle(.bordered)

                Spacer()
            }
            .padding()
            .navigationDestination(isPresented: $showArchive) {
                ArchiveView(store: store)
            }
        }
        .onAppear { store.reload() }
        .fullScreenCover(item: $capture, onDismiss: { store.reload() }) { kind in
            CaptureScreen(kind: kind)
        }
    }

    private func menuButton(_ kind: CaptureKind, subtitle: String) -> some View {
        Button {
            capture = kind
        } label: {
            menuLabel(title: kind.title, subtitle: subtitle, systemImage: kind.systemImage)
        }
        .buttonStyle(.borderedProminent)
    }

    private func menuLabel(title: String, subtitle: String, systemImage: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: systemImage)
                .font(.title)
                .frame(width: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3.bold())
                Text(subtitle).font(.caption).opacity(0.85)
            }
            Spacer()
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
    }
}
