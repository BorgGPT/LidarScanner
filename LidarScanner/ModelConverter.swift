import Foundation
import ModelIO
import simd

/// Converte un USDZ della ricostruzione in OBJ + MTL + texture, impacchettati in uno zip
/// (un solo file da condividere; in Blender si estrae e si importa l'.obj).
enum ModelConverter {
    enum ConversionError: LocalizedError {
        case noMesh
        case zipFailed
        var errorDescription: String? {
            switch self {
            case .noMesh: return "Nel modello non c'è nessuna mesh da convertire."
            case .zipFailed: return "Impossibile creare lo zip."
            }
        }
    }

    /// `enhanceTexture`: passa la texture di colore nel modello di super-risoluzione (TextureEnhancer).
    /// Se il miglioramento fallisce si tiene la texture originale (l'export non si blocca).
    static func exportOBJZip(from usdz: URL, enhanceTexture: Bool = false) throws -> URL {
        let base = usdz.deletingPathExtension().lastPathComponent
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("OBJ-\(UUID().uuidString)", isDirectory: true)
        let folder = work.appendingPathComponent(base, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let asset = MDLAsset(url: usdz)
        asset.loadTextures()
        let meshes = asset.childObjects(of: MDLMesh.self).compactMap { $0 as? MDLMesh }
        guard !meshes.isEmpty else { throw ConversionError.noMesh }

        let objName = "\(safeFileName(base)).obj"
        let mtlName = "\(safeFileName(base)).mtl"
        var obj = "# Borg does 3D\nmtllib \(mtlName)\n"
        var mtl = "# Borg does 3D\n"
        var vertexOffset = 1
        var textureIndex = 0

        for (meshIndex, mesh) in meshes.enumerated() {
            guard let positions = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributePosition, as: .float3)
            else { continue }
            let uvs = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeTextureCoordinate, as: .float2)
            let normals = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeNormal, as: .float3)
            let count = mesh.vertexCount
            let transform = worldTransform(of: mesh)
            let normalMatrix = simd_float3x3(SIMD3(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z),
                                             SIMD3(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z),
                                             SIMD3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z))
                .inverse.transpose

            obj += "o \(safeFileName(base))_\(meshIndex)\n"
            var lines: [String] = []
            lines.reserveCapacity(count * 3)
            for i in 0..<count {
                let p = read3(positions, i)
                let w = transform * SIMD4<Float>(p, 1)
                lines.append("v \(w.x) \(w.y) \(w.z)")
            }
            if let uvs {
                for i in 0..<count {
                    let t = read2(uvs, i)
                    lines.append("vt \(t.x) \(t.y)")
                }
            }
            if let normals {
                for i in 0..<count {
                    let n = simd_normalize(normalMatrix * read3(normals, i))
                    lines.append("vn \(n.x) \(n.y) \(n.z)")
                }
            }
            obj += lines.joined(separator: "\n") + "\n"

            let submeshes = (mesh.submeshes as? [MDLSubmesh]) ?? []
            for (subIndex, submesh) in submeshes.enumerated() where submesh.geometryType == .triangles {
                let materialName = "materiale_\(meshIndex)_\(subIndex)"
                mtl += "\nnewmtl \(materialName)\nKa 1 1 1\nKs 0 0 0\nd 1\nillum 1\n"
                if let property = submesh.material?.property(with: .baseColor) {
                    if let texture = property.textureSamplerValue?.texture {
                        textureIndex += 1
                        let file = "\(safeFileName(base))_colore_\(textureIndex).png"
                        let fileURL = folder.appendingPathComponent(file)
                        if texture.write(to: fileURL) {
                            if enhanceTexture {
                                try? TextureEnhancer.enhancePNG(at: fileURL, to: fileURL)
                            }
                            mtl += "Kd 1 1 1\nmap_Kd \(file)\n"
                        } else {
                            mtl += "Kd 0.8 0.8 0.8\n"
                        }
                    } else if property.type == .float3 {
                        let c = property.float3Value
                        mtl += "Kd \(c.x) \(c.y) \(c.z)\n"
                    } else {
                        mtl += "Kd 0.8 0.8 0.8\n"
                    }
                } else {
                    mtl += "Kd 0.8 0.8 0.8\n"
                }
                // Normal map (rilievi fini che la mesh ridotta non ha): Blender la importa da map_Bump.
                if let normalTexture = submesh.material?.property(with: .tangentSpaceNormal)?.textureSamplerValue?.texture {
                    textureIndex += 1
                    let file = "\(safeFileName(base))_normale_\(textureIndex).png"
                    if normalTexture.write(to: folder.appendingPathComponent(file)) {
                        mtl += "map_Bump -bm 1 \(file)\n"
                    }
                }

                obj += "usemtl \(materialName)\n"
                let indexBuffer = submesh.indexBuffer(asIndexType: .uInt32)
                let map = indexBuffer.map()
                let indices = map.bytes.assumingMemoryBound(to: UInt32.self)
                var faces: [String] = []
                faces.reserveCapacity(submesh.indexCount / 3)
                for t in 0..<(submesh.indexCount / 3) {
                    let a = Int(indices[t * 3]) + vertexOffset
                    let b = Int(indices[t * 3 + 1]) + vertexOffset
                    let c = Int(indices[t * 3 + 2]) + vertexOffset
                    faces.append("f \(corner(a, uvs != nil, normals != nil)) \(corner(b, uvs != nil, normals != nil)) \(corner(c, uvs != nil, normals != nil))")
                }
                obj += faces.joined(separator: "\n") + "\n"
            }
            vertexOffset += count
        }

        try Data(obj.utf8).write(to: folder.appendingPathComponent(objName))
        try Data(mtl.utf8).write(to: folder.appendingPathComponent(mtlName))
        return try zip(folder)
    }

    // MARK: - Aiuti

    private static func corner(_ index: Int, _ hasUV: Bool, _ hasNormal: Bool) -> String {
        switch (hasUV, hasNormal) {
        case (true, true): return "\(index)/\(index)/\(index)"
        case (true, false): return "\(index)/\(index)"
        case (false, true): return "\(index)//\(index)"
        case (false, false): return "\(index)"
        }
    }

    private static func read3(_ data: MDLVertexAttributeData, _ i: Int) -> SIMD3<Float> {
        let p = data.dataStart.advanced(by: i * data.stride).assumingMemoryBound(to: Float.self)
        return SIMD3(p[0], p[1], p[2])
    }

    private static func read2(_ data: MDLVertexAttributeData, _ i: Int) -> SIMD2<Float> {
        let p = data.dataStart.advanced(by: i * data.stride).assumingMemoryBound(to: Float.self)
        return SIMD2(p[0], p[1])
    }

    private static func worldTransform(of object: MDLObject) -> simd_float4x4 {
        var matrix = object.transform?.matrix ?? matrix_identity_float4x4
        var parent = object.parent
        while let current = parent {
            matrix = (current.transform?.matrix ?? matrix_identity_float4x4) * matrix
            parent = current.parent
        }
        return matrix
    }

    /// Nomi senza spazi per i riferimenti dentro OBJ/MTL.
    private static func safeFileName(_ name: String) -> String {
        name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." ? $0 : "_" }
            .reduce(into: "") { $0.append($1) }
    }

    /// Zip della cartella con NSFileCoordinator (.forUploading), senza librerie esterne.
    private static func zip(_ folder: URL) throws -> URL {
        var result: URL?
        var copyError: Error?
        var coordinatorError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: [.forUploading],
                                       error: &coordinatorError) { zipURL in
            let destination = folder.deletingLastPathComponent()
                .appendingPathComponent("\(folder.lastPathComponent) (OBJ).zip")
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: zipURL, to: destination)
                result = destination
            } catch {
                copyError = error
            }
        }
        if let error = (coordinatorError as Error?) ?? copyError { throw error }
        guard let result else { throw ConversionError.zipFailed }
        return result
    }
}
