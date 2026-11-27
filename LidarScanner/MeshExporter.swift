import ARKit
import simd

enum ExportFormat: String, CaseIterable, Identifiable {
    case obj = "OBJ"
    case ply = "PLY"
    var id: String { rawValue }
    var fileExtension: String { rawValue.lowercased() }
}

/// Converte le ARMeshAnchor in un unico file OBJ (testo) o PLY (binario), in coordinate mondo e in metri,
/// con un colore per vertice preso dai fotogrammi della camera.
/// - OBJ: Y in alto, come ARKit (l'importer OBJ di Blender converte da solo, impostazioni di default).
/// - PLY: convertito a Z in alto, come Blender (l'importer PLY non converte).
enum MeshExporter {
    struct MeshData {
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var faces: [SIMD3<UInt32>] = []
        var colors: [SIMD3<UInt8>] = []
    }

    static func export(anchors: [ARMeshAnchor], keyframes: [ColorKeyframe], format: ExportFormat) throws -> URL {
        var mesh = collect(anchors)
        mesh.colors = ColorSampler.colors(for: mesh.positions, keyframes: keyframes)
        return try write(mesh, format: format, prefix: "Scan")
    }

    /// Scrive una mesh già pronta (positions, normals, colors e faces della stessa lunghezza).
    static func write(_ mesh: MeshData, format: ExportFormat, prefix: String) throws -> URL {
        let url = try makeURL(ext: format.fileExtension, prefix: prefix)
        switch format {
        case .obj: try writeOBJ(mesh, to: url)
        case .ply: try writePLY(mesh, to: url)
        }
        return url
    }

    // MARK: - Mesh della modalità HD

    /// I triangoli della GPU arrivano separati (3 vertici ciascuno, 28 byte per vertice:
    /// posizione, normale, colore RGBA): qui si uniscono i vertici uguali e si fanno le normali lisce.
    static func weld(_ data: Data, vertexCount: Int, stride: Int) -> MeshData {
        var mesh = MeshData()
        var lookup: [SIMD3<Float>: UInt32] = [:]
        lookup.reserveCapacity(vertexCount / 4)
        var normalSums: [SIMD3<Float>] = []

        data.withUnsafeBytes { raw in
            let triangles = min(vertexCount, raw.count / stride) / 3
            mesh.faces.reserveCapacity(triangles)
            for t in 0..<triangles {
                var ids = SIMD3<UInt32>(0, 0, 0)
                for k in 0..<3 {
                    let o = (t * 3 + k) * stride
                    let p = SIMD3<Float>(raw.loadUnaligned(fromByteOffset: o, as: Float.self),
                                         raw.loadUnaligned(fromByteOffset: o + 4, as: Float.self),
                                         raw.loadUnaligned(fromByteOffset: o + 8, as: Float.self))
                    let n = SIMD3<Float>(raw.loadUnaligned(fromByteOffset: o + 12, as: Float.self),
                                         raw.loadUnaligned(fromByteOffset: o + 16, as: Float.self),
                                         raw.loadUnaligned(fromByteOffset: o + 20, as: Float.self))
                    let id: UInt32
                    if let existing = lookup[p] {
                        id = existing
                    } else {
                        id = UInt32(mesh.positions.count)
                        lookup[p] = id
                        mesh.positions.append(p)
                        mesh.colors.append(SIMD3(raw[o + 24], raw[o + 25], raw[o + 26]))
                        normalSums.append(SIMD3(0, 0, 0))
                    }
                    normalSums[Int(id)] += n
                    ids[k] = id
                }
                if ids.x != ids.y && ids.y != ids.z && ids.x != ids.z {
                    mesh.faces.append(ids)
                }
            }
        }

        mesh.normals = normalSums.map { sum in
            let length = simd_length(sum)
            return length > 0 ? sum / length : SIMD3<Float>(0, 1, 0)
        }
        return mesh
    }

    // MARK: - Lettura buffer ARKit

    static func collect(_ anchors: [ARMeshAnchor]) -> MeshData {
        var data = MeshData()
        for anchor in anchors {
            let geometry = anchor.geometry
            let transform = anchor.transform
            let base = UInt32(data.positions.count)

            let vertices = geometry.vertices
            let normals = geometry.normals
            data.positions.reserveCapacity(data.positions.count + vertices.count)
            for i in 0..<vertices.count {
                let v = read3(vertices, i)
                let w = transform * SIMD4<Float>(v, 1)
                data.positions.append(SIMD3(w.x, w.y, w.z))

                if i < normals.count {
                    let n = read3(normals, i)
                    let wn = transform * SIMD4<Float>(n, 0)
                    data.normals.append(simd_normalize(SIMD3(wn.x, wn.y, wn.z)))
                } else {
                    data.normals.append(SIMD3(0, 1, 0))
                }
            }

            let faces = geometry.faces
            guard faces.indexCountPerPrimitive == 3 else { continue }
            let pointer = faces.buffer.contents()
            for f in 0..<faces.count {
                let start = pointer.advanced(by: f * 3 * faces.bytesPerIndex)
                let a, b, c: UInt32
                if faces.bytesPerIndex == 4 {
                    let p = start.assumingMemoryBound(to: UInt32.self)
                    (a, b, c) = (p[0], p[1], p[2])
                } else {
                    let p = start.assumingMemoryBound(to: UInt16.self)
                    (a, b, c) = (UInt32(p[0]), UInt32(p[1]), UInt32(p[2]))
                }
                data.faces.append(SIMD3(a + base, b + base, c + base))
            }
        }
        return data
    }

    private static func read3(_ source: ARGeometrySource, _ index: Int) -> SIMD3<Float> {
        let p = source.buffer.contents()
            .advanced(by: source.offset + source.stride * index)
            .assumingMemoryBound(to: Float.self)
        return SIMD3(p[0], p[1], p[2])
    }

    // MARK: - File

    private static func makeURL(ext: String, prefix: String) throws -> URL {
        let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return docs.appendingPathComponent("\(prefix)_\(formatter.string(from: Date())).\(ext)")
    }

    private static func writeOBJ(_ mesh: MeshData, to url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }

        var chunk = "# LidarScanner\no Scan\n"
        chunk.reserveCapacity(1 << 20)
        func flushIfNeeded(force: Bool = false) throws {
            if force || chunk.utf8.count > (1 << 20) {
                try handle.write(contentsOf: Data(chunk.utf8))
                chunk.removeAll(keepingCapacity: true)
            }
        }

        // Colori nel formato esteso "v x y z r g b" (r g b da 0 a 1)
        for i in 0..<mesh.positions.count {
            let p = mesh.positions[i], c = mesh.colors[i]
            chunk += "v \(p.x) \(p.y) \(p.z) \(Float(c.x) / 255) \(Float(c.y) / 255) \(Float(c.z) / 255)\n"
            try flushIfNeeded()
        }
        for n in mesh.normals {
            chunk += "vn \(n.x) \(n.y) \(n.z)\n"
            try flushIfNeeded()
        }
        for f in mesh.faces {
            let a = f.x + 1, b = f.y + 1, c = f.z + 1 // OBJ è 1-based
            chunk += "f \(a)//\(a) \(b)//\(b) \(c)//\(c)\n"
            try flushIfNeeded()
        }
        try flushIfNeeded(force: true)
    }

    private static func writePLY(_ mesh: MeshData, to url: URL) throws {
        var data = Data()
        let header = """
        ply
        format binary_little_endian 1.0
        comment LidarScanner (Z up, metri)
        element vertex \(mesh.positions.count)
        property float x
        property float y
        property float z
        property float nx
        property float ny
        property float nz
        property uchar red
        property uchar green
        property uchar blue
        element face \(mesh.faces.count)
        property list uchar int vertex_indices
        end_header

        """
        data.append(Data(header.utf8))
        data.reserveCapacity(data.count + mesh.positions.count * 27 + mesh.faces.count * 13)

        func append<T>(_ value: T) {
            withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
        }

        // ARKit (Y su, -Z avanti) -> Blender (Z su): (x, y, z) -> (x, -z, y)
        for i in 0..<mesh.positions.count {
            let p = mesh.positions[i], n = mesh.normals[i]
            append(p.x); append(-p.z); append(p.y)
            append(n.x); append(-n.z); append(n.y)
            let c = mesh.colors[i]
            append(c.x); append(c.y); append(c.z)
        }
        for f in mesh.faces {
            append(UInt8(3))
            append(Int32(f.x)); append(Int32(f.y)); append(Int32(f.z))
        }
        try data.write(to: url, options: .atomic)
    }
}
