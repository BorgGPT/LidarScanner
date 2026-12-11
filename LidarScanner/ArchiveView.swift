import SwiftUI
import QuickLook
import QuickLookThumbnailing

/// Archivio: tutte le scansioni salvate, con anteprima 3D, esportazione, rinomina ed eliminazione.
struct ArchiveView: View {
    @ObservedObject var store: ScanStore
    @State private var previewURL: URL?
    @State private var exported: ExportedFile?
    @State private var working: String?
    @State private var renaming: ScanItem?
    @State private var newName = ""
    @State private var deleting: ScanItem?
    @State private var message: String?

    var body: some View {
        List {
            if store.items.isEmpty {
                ContentUnavailableView("Archivio vuoto",
                                       systemImage: "tray",
                                       description: Text("Le catture di oggetti e ambienti compaiono qui."))
            }
            ForEach(ScanItem.Category.allCases, id: \.self) { category in
                let items = store.items(in: category)
                if !items.isEmpty {
                    Section(category.rawValue) {
                        ForEach(items) { item in
                            row(item)
                        }
                    }
                }
            }
        }
        .navigationTitle("Archivio")
        .onAppear { store.reload() }
        .refreshable { store.reload() }
        .overlay {
            if let working {
                ProgressView(working)
                    .padding()
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .quickLookPreview($previewURL)
        .sheet(item: $exported) { file in
            ShareSheet(items: [file.url])
        }
        .alert("Rinomina", isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } }
        )) {
            TextField("Nome", text: $newName)
            Button("Annulla", role: .cancel) { renaming = nil }
            Button("Salva") {
                if let item = renaming { message = store.rename(item, to: newName) }
                renaming = nil
            }
        }
        .confirmationDialog("Eliminare la scansione?", isPresented: Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible) {
            Button("Elimina", role: .destructive) {
                if let item = deleting { store.delete(item) }
                deleting = nil
            }
        } message: {
            Text("\(deleting?.name ?? "") verrà cancellata dall'iPhone. Non si può annullare.")
        }
        .alert("Attenzione", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    private func row(_ item: ScanItem) -> some View {
        Button {
            previewURL = item.url
        } label: {
            HStack(spacing: 12) {
                Thumbnail(url: item.url)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text("\(item.date.formatted(date: .abbreviated, time: .shortened)) · \(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)) · \(item.url.pathExtension.uppercased())")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .contextMenu { actions(item) }
        .swipeActions {
            Button(role: .destructive) { deleting = item } label: { Label("Elimina", systemImage: "trash") }
            Button { startRename(item) } label: { Label("Rinomina", systemImage: "pencil") }
        }
    }

    @ViewBuilder
    private func actions(_ item: ScanItem) -> some View {
        Button { previewURL = item.url } label: { Label("Anteprima", systemImage: "cube") }
        if item.isUSDZ {
            Menu {
                ForEach(ExportOption.allCases) { option in
                    Button { export(item, option) } label: { Label(option.title, systemImage: option.systemImage) }
                }
            } label: {
                Label("Esporta", systemImage: "square.and.arrow.up")
            }
        } else {
            Button { exported = ExportedFile(url: item.url) } label: {
                Label("Esporta \(item.url.pathExtension.uppercased())", systemImage: "square.and.arrow.up")
            }
        }
        Button { startRename(item) } label: { Label("Rinomina", systemImage: "pencil") }
        Button(role: .destructive) { deleting = item } label: { Label("Elimina", systemImage: "trash") }
    }

    private func startRename(_ item: ScanItem) {
        newName = item.name
        renaming = item
    }

    private func export(_ item: ScanItem, _ option: ExportOption) {
        let url = item.url
        let closeBottom = item.category == .oggetti
        working = option.workingMessage
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try option.makeFile(from: url, closeBottom: closeBottom) }
            }.value
            working = nil
            switch result {
            case .success(let file): exported = ExportedFile(url: file)
            case .failure(let error): message = "Esportazione non riuscita: \(error.localizedDescription)"
            }
        }
    }
}

/// Miniatura generata da QuickLook (per gli USDZ mostra il modello).
private struct Thumbnail: View {
    let url: URL
    @Environment(\.displayScale) private var scale
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(.quaternary)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "cube.transparent")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) {
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 56, height: 56),
                                                       scale: scale, representationTypes: .thumbnail)
            if let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
                image = representation.uiImage
            }
        }
    }
}
