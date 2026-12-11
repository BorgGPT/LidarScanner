import Foundation
import ModelIO
import simd

/// Prepara il modello per la stampa 3D: dall'USDZ di Object Capture ricava una mesh CHIUSA
/// (watertight, un solo pezzo) e la esporta in STL binario. In più esporta l'STL "originale",
/// cioè la mesh così com'è, senza riparazioni.
///
/// Algoritmo (prototipo equivalente in E:\LidarScanner\_strumenti\remesh\repair.py):
/// voxelizzazione del guscio → chiusura del fondo → dilatazione → riempimento dell'esterno →
/// erosione → componente più grande → campo sfocato → tetraedri marcianti → Taubin → STL in mm, Z in alto.
///
/// Le funzioni sono sincrone e pesanti (qualche secondo): chiamarle fuori dal main thread.
enum MeshRepair {
    enum RepairError: LocalizedError {
        case noMesh
        case invalidSize
        case noSolid
        case writeFailed(String)
        var errorDescription: String? {
            switch self {
            case .noMesh:
                return "Nel modello non c'è nessuna mesh da esportare."
            case .invalidSize:
                return "Le dimensioni del modello non sono valide."
            case .noSolid:
                return "Non è stato possibile ottenere un solido chiuso: la scansione è troppo aperta o troppo sottile."
            case .writeFailed(let detail):
                return "Impossibile scrivere il file STL (\(detail))."
            }
        }
    }

    // MARK: - API

    /// STL riparato: mesh chiusa, in millimetri, Z in alto. `closeBottom` chiude il fondo
    /// degli oggetti appoggiati sul tavolo (che altrimenti escono aperti sotto).
    static func exportPrintableSTL(from usdz: URL, closeBottom: Bool) throws -> URL {
        let mesh = try loadWorldMesh(usdz)
        let repaired = try repair(mesh, closeBottom: closeBottom)
        return try writeSTL(repaired, name: usdz.deletingPathExtension().lastPathComponent + " (stampa).stl")
    }

    /// STL della mesh originale, non riparata (può avere buchi), in millimetri, Z in alto.
    static func exportOriginalSTL(from usdz: URL) throws -> URL {
        let mesh = try loadWorldMesh(usdz)
        return try writeSTL(mesh, name: usdz.deletingPathExtension().lastPathComponent + " (originale).stl")
    }

    // MARK: - Tipi

    private struct TriMesh {
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []   // 3 per triangolo
        var triangleCount: Int { indices.count / 3 }
    }

    private struct Grid {
        let nx: Int, ny: Int, nz: Int
        let h: Float
        let origin: SIMD3<Float>   // angolo minimo del box della mesh (cella 0 = margine)
        var count: Int { nx * ny * nz }
        func index(_ x: Int, _ y: Int, _ z: Int) -> Int { x + nx * (y + ny * z) }
        /// Centro della cella (x, y, z) in coordinate mondo.
        func position(_ x: Int, _ y: Int, _ z: Int) -> SIMD3<Float> {
            origin + (SIMD3<Float>(Float(x), Float(y), Float(z)) - Float(MeshRepair.margin) + 0.5) * h
        }
    }

    private static let margin = 4          // celle di margine per lato
    private static let radius = 2          // raggio di dilatazione/erosione (celle)
    private static let resolution: Float = 256
    private static let minCellSize: Float = 0.0005   // 0,5 mm
    private static let threshold: UInt8 = 14         // conteggio 3x3x3 >= 14  <=>  campo > 0,5 (iso a 13,5/27)

    // MARK: - Caricamento

    /// Tutte le mesh del modello in coordinate mondo, triangoli dalle submesh.
    private static func loadWorldMesh(_ url: URL) throws -> TriMesh {
        let asset = MDLAsset(url: url)
        let meshes = asset.childObjects(of: MDLMesh.self).compactMap { $0 as? MDLMesh }
        var result = TriMesh()
        for mesh in meshes {
            guard let positions = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributePosition, as: .float3)
            else { continue }
            let count = mesh.vertexCount
            let transform = worldTransform(of: mesh)
            let offset = result.positions.count
            result.positions.reserveCapacity(offset + count)
            for i in 0..<count {
                let p = read3(positions, i)
                let w = transform * SIMD4<Float>(p, 1)
                result.positions.append(SIMD3<Float>(w.x, w.y, w.z))
            }
            let submeshes = (mesh.submeshes as? [MDLSubmesh]) ?? []
            for submesh in submeshes where submesh.geometryType == .triangles {
                let indexBuffer = submesh.indexBuffer(asIndexType: .uInt32)
                let map = indexBuffer.map()
                let indices = map.bytes.assumingMemoryBound(to: UInt32.self)
                for t in 0..<(submesh.indexCount / 3) {
                    let a = Int(indices[t * 3]), b = Int(indices[t * 3 + 1]), c = Int(indices[t * 3 + 2])
                    guard a < count, b < count, c < count else { continue }
                    let pa = result.positions[offset + a], pb = result.positions[offset + b], pc = result.positions[offset + c]
                    guard isFinite(pa), isFinite(pb), isFinite(pc) else { continue }
                    result.indices.append(UInt32(offset + a))
                    result.indices.append(UInt32(offset + b))
                    result.indices.append(UInt32(offset + c))
                }
            }
        }
        guard result.triangleCount > 0 else { throw RepairError.noMesh }
        return result
    }

    private static func isFinite(_ p: SIMD3<Float>) -> Bool {
        p.x.isFinite && p.y.isFinite && p.z.isFinite
    }

    private static func read3(_ data: MDLVertexAttributeData, _ i: Int) -> SIMD3<Float> {
        let p = data.dataStart.advanced(by: i * data.stride).assumingMemoryBound(to: Float.self)
        return SIMD3(p[0], p[1], p[2])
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

    // MARK: - Riparazione

    private static func repair(_ mesh: TriMesh, closeBottom: Bool) throws -> TriMesh {
        // Box dei soli vertici usati dai triangoli.
        var used = [Bool](repeating: false, count: mesh.positions.count)
        for i in mesh.indices { used[Int(i)] = true }
        var lo = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)
        for (i, p) in mesh.positions.enumerated() where used[i] {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        let extent = hi - lo
        let maxExtent = max(extent.x, max(extent.y, extent.z))
        guard maxExtent.isFinite, maxExtent > 0 else { throw RepairError.invalidSize }

        // 2. Griglia
        let h = max(maxExtent / resolution, minCellSize)
        let grid = Grid(nx: Int((extent.x / h).rounded(.down)) + 1 + 2 * margin,
                        ny: Int((extent.y / h).rounded(.down)) + 1 + 2 * margin,
                        nz: Int((extent.z / h).rounded(.down)) + 1 + 2 * margin,
                        h: h, origin: lo)

        // 3. Guscio
        var shell = [UInt8](repeating: 0, count: grid.count)
        rasterize(mesh, grid: grid, shell: &shell)

        // 4. Chiusura del fondo
        if closeBottom { closeBottomLayer(&shell, grid: grid) }

        // 5. Dilatazione
        var work = boxDilate(shell, grid: grid, radius: radius, edgeSet: false)
        shell = []

        // 6. Esterno (flood fill 6-connesso dall'angolo 0,0,0); solido = tutto il resto
        var exterior = [UInt8](repeating: 0, count: grid.count)
        _ = flood(seed: 0, allowed: work, allowedValue: 0, visited: &exterior, grid: grid)
        work = []
        for i in 0..<exterior.count { exterior[i] = exterior[i] == 0 ? 1 : 0 }
        var solid = exterior
        exterior = []

        // 7. Erosione = complemento della dilatazione del complemento (fuori griglia = non solido)
        for i in 0..<solid.count { solid[i] = 1 - solid[i] }
        solid = boxDilate(solid, grid: grid, radius: radius, edgeSet: true)
        for i in 0..<solid.count { solid[i] = 1 - solid[i] }

        // 8. Componente connessa più grande
        var seen = [UInt8](repeating: 0, count: grid.count)
        var bestSeed = -1
        var bestSize = 0
        for i in 0..<solid.count where solid[i] == 1 && seen[i] == 0 {
            let size = flood(seed: i, allowed: solid, allowedValue: 1, visited: &seen, grid: grid)
            if size > bestSize { bestSize = size; bestSeed = i }
        }
        guard bestSeed >= 0 else { throw RepairError.noSolid }
        var keep = [UInt8](repeating: 0, count: grid.count)
        _ = flood(seed: bestSeed, allowed: solid, allowedValue: 1, visited: &keep, grid: grid)
        seen = []
        solid = []

        // 9. Superficie
        let counts = blurCounts(keep, grid: grid)
        keep = []
        var surface = marchingTetrahedra(counts, grid: grid)
        guard surface.triangleCount > 0 else { throw RepairError.noSolid }
        // Il campo sfocato può staccare qualche frammento sottile: si tiene il pezzo più grande.
        surface = largestComponent(surface)
        guard surface.triangleCount > 0 else { throw RepairError.noSolid }

        // 10. Lisciatura
        taubinSmooth(&surface, iterations: 6, lambda: 0.5, mu: -0.53)
        return surface
    }

    /// 3. Marca le celle toccate da ogni triangolo, campionato con passo <= h/2 (baricentriche).
    private static func rasterize(_ mesh: TriMesh, grid: Grid, shell: inout [UInt8]) {
        let step = grid.h * 0.5
        let invH = 1 / grid.h
        for t in 0..<mesh.triangleCount {
            let a = mesh.positions[Int(mesh.indices[t * 3])]
            let b = mesh.positions[Int(mesh.indices[t * 3 + 1])]
            let c = mesh.positions[Int(mesh.indices[t * 3 + 2])]
            let longest = max(simd_length(b - a), max(simd_length(c - b), simd_length(a - c)))
            let nf = min((longest / step).rounded(.up), 4096)
            let n = nf.isFinite ? max(1, Int(nf)) : 1
            let ab = b - a, ac = c - a
            for i in 0...n {
                let u = Float(i) / Float(n)
                for j in 0...(n - i) {
                    let v = Float(j) / Float(n)
                    let p = a + u * ab + v * ac
                    let q = (p - grid.origin) * invH
                    let x = min(max(Int(q.x.rounded(.down)) + margin, 0), grid.nx - 1)
                    let y = min(max(Int(q.y.rounded(.down)) + margin, 0), grid.ny - 1)
                    let z = min(max(Int(q.z.rounded(.down)) + margin, 0), grid.nz - 1)
                    shell[grid.index(x, y, z)] = 1
                }
            }
        }
    }

    /// 4. Chiude il fondo: nei 3 strati più bassi del guscio, proietta su XZ, riempie in 2D l'interno
    /// del contorno (flood fill 4-connesso dall'esterno) e marca quelle celle nello strato più basso.
    private static func closeBottomLayer(_ shell: inout [UInt8], grid: Grid) {
        let nx = grid.nx, ny = grid.ny, nz = grid.nz
        var lowest = -1
        search: for y in 0..<ny {
            for z in 0..<nz {
                for x in 0..<nx where shell[grid.index(x, y, z)] != 0 {
                    lowest = y
                    break search
                }
            }
        }
        guard lowest >= 0 else { return }
        var mask = [UInt8](repeating: 0, count: nx * nz)   // indice x + nx * z
        for y in lowest...min(lowest + 2, ny - 1) {
            for z in 0..<nz {
                for x in 0..<nx where shell[grid.index(x, y, z)] != 0 {
                    mask[x + nx * z] = 1
                }
            }
        }
        var reached = [UInt8](repeating: 0, count: nx * nz)
        var stack: [Int] = [0]
        reached[0] = 1
        while let cell = stack.popLast() {
            let x = cell % nx, z = cell / nx
            if x > 0, mask[cell - 1] == 0, reached[cell - 1] == 0 { reached[cell - 1] = 1; stack.append(cell - 1) }
            if x < nx - 1, mask[cell + 1] == 0, reached[cell + 1] == 0 { reached[cell + 1] = 1; stack.append(cell + 1) }
            if z > 0, mask[cell - nx] == 0, reached[cell - nx] == 0 { reached[cell - nx] = 1; stack.append(cell - nx) }
            if z < nz - 1, mask[cell + nx] == 0, reached[cell + nx] == 0 { reached[cell + nx] = 1; stack.append(cell + nx) }
        }
        for z in 0..<nz {
            for x in 0..<nx where mask[x + nx * z] == 0 && reached[x + nx * z] == 0 {
                shell[grid.index(x, lowest, z)] = 1
            }
        }
    }

    /// Dilatazione con cubo (2r+1)^3, separabile (un passaggio per asse).
    /// `edgeSet`: le celle fuori dalla griglia contano come "accese" (serve a fare l'erosione).
    private static func boxDilate(_ source: [UInt8], grid: Grid, radius r: Int, edgeSet: Bool) -> [UInt8] {
        var current = source
        var next = [UInt8](repeating: 0, count: source.count)
        for axis in 0..<3 {
            dilateAxis(current, &next, grid: grid, axis: axis, radius: r, edgeSet: edgeSet)
            swap(&current, &next)
        }
        return current
    }

    private static func dilateAxis(_ src: [UInt8], _ dst: inout [UInt8], grid: Grid, axis: Int, radius r: Int, edgeSet: Bool) {
        let dims = [grid.nx, grid.ny, grid.nz]
        let strides = [1, grid.nx, grid.nx * grid.ny]
        let b = (axis + 1) % 3, c = (axis + 2) % 3
        let length = dims[axis], stride = strides[axis]
        let start = edgeSet ? 0 : r + 1
        for ic in 0..<dims[c] {
            for ib in 0..<dims[b] {
                let base = ib * strides[b] + ic * strides[c]
                var since = start                  // celle dall'ultima accesa (r+1 = nessuna vicina)
                for i in 0..<length {
                    let idx = base + i * stride
                    if src[idx] != 0 { since = 0 } else if since <= r { since += 1 }
                    dst[idx] = since <= r ? 1 : 0
                }
                since = start
                var i = length - 1
                while i >= 0 {
                    let idx = base + i * stride
                    if src[idx] != 0 { since = 0 } else if since <= r { since += 1 }
                    if since <= r { dst[idx] = 1 }
                    i -= 1
                }
            }
        }
    }

    /// Flood fill 6-connesso. Visita le celle con `allowed[idx] == allowedValue` non ancora in `visited`.
    /// Ritorna il numero di celle visitate.
    private static func flood(seed: Int, allowed: [UInt8], allowedValue: UInt8, visited: inout [UInt8], grid: Grid) -> Int {
        guard allowed[seed] == allowedValue, visited[seed] == 0 else { return 0 }
        let nx = grid.nx, ny = grid.ny, nxy = grid.nx * grid.ny
        var stack: [Int32] = [Int32(seed)]
        visited[seed] = 1
        var count = 0
        while let top = stack.popLast() {
            let idx = Int(top)
            count += 1
            let x = idx % nx, y = (idx / nx) % ny, z = idx / nxy
            if x > 0 { let n = idx - 1; if allowed[n] == allowedValue, visited[n] == 0 { visited[n] = 1; stack.append(Int32(n)) } }
            if x < nx - 1 { let n = idx + 1; if allowed[n] == allowedValue, visited[n] == 0 { visited[n] = 1; stack.append(Int32(n)) } }
            if y > 0 { let n = idx - nx; if allowed[n] == allowedValue, visited[n] == 0 { visited[n] = 1; stack.append(Int32(n)) } }
            if y < ny - 1 { let n = idx + nx; if allowed[n] == allowedValue, visited[n] == 0 { visited[n] = 1; stack.append(Int32(n)) } }
            if z > 0 { let n = idx - nxy; if allowed[n] == allowedValue, visited[n] == 0 { visited[n] = 1; stack.append(Int32(n)) } }
            if z < grid.nz - 1 { let n = idx + nxy; if allowed[n] == allowedValue, visited[n] == 0 { visited[n] = 1; stack.append(Int32(n)) } }
        }
        return count
    }

    /// Somma sul cubo 3x3x3 (0...27) dell'occupazione 0/1; fuori griglia = 0. Campo = conteggio / 27.
    private static func blurCounts(_ occupancy: [UInt8], grid: Grid) -> [UInt8] {
        var current = occupancy
        var next = [UInt8](repeating: 0, count: occupancy.count)
        let dims = [grid.nx, grid.ny, grid.nz]
        let strides = [1, grid.nx, grid.nx * grid.ny]
        for axis in 0..<3 {
            let b = (axis + 1) % 3, c = (axis + 2) % 3
            let length = dims[axis], stride = strides[axis]
            for ic in 0..<dims[c] {
                for ib in 0..<dims[b] {
                    let base = ib * strides[b] + ic * strides[c]
                    for i in 0..<length {
                        let idx = base + i * stride
                        var sum = current[idx]
                        if i > 0 { sum += current[idx - stride] }
                        if i < length - 1 { sum += current[idx + stride] }
                        next[idx] = sum
                    }
                }
            }
            swap(&current, &next)
        }
        return current
    }

    // MARK: - Tetraedri marcianti

    /// Angoli della cella (dx, dy, dz), 0...7.
    private static let cornerOffsets: [(Int, Int, Int)] = [
        (0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0), (0, 0, 1), (1, 0, 1), (1, 1, 1), (0, 1, 1)
    ]
    /// 6 tetraedri intorno alla diagonale 0-6.
    private static let tetrahedra: [[Int]] = [
        [0, 6, 1, 2], [0, 6, 2, 3], [0, 6, 3, 7], [0, 6, 7, 4], [0, 6, 4, 5], [0, 6, 5, 1]
    ]

    /// Isosuperficie a 0,5 del campo (conteggi/27). Un vertice per spigolo (chiave = coppia di indici globali),
    /// quindi mesh indicizzata e chiusa. Normali dei triangoli verso la parte a campo più basso.
    private static func marchingTetrahedra(_ counts: [UInt8], grid: Grid) -> TriMesh {
        let nx = grid.nx, ny = grid.ny, nz = grid.nz
        let total = grid.count
        let iso: Float = 13.5
        var offsets = [Int](repeating: 0, count: 8)
        for k in 0..<8 {
            let o = cornerOffsets[k]
            offsets[k] = o.0 + nx * o.1 + nx * ny * o.2
        }
        var result = TriMesh()
        var edgeVertex: [Int: UInt32] = [:]
        var ids = [Int](repeating: 0, count: 8)
        var cornerPositions = [SIMD3<Float>](repeating: .zero, count: 8)
        var cx = 0, cy = 0, cz = 0

        // Posizione del vertice sullo spigolo tra gli angoli a e b della cella corrente.
        func vertexOnEdge(_ a: Int, _ b: Int) -> UInt32 {
            var ka = a, kb = b
            if ids[ka] > ids[kb] { swap(&ka, &kb) }
            let key = ids[ka] * total + ids[kb]
            if let existing = edgeVertex[key] { return existing }
            let va = Float(counts[ids[ka]]), vb = Float(counts[ids[kb]])
            let t = (iso - va) / (vb - va)
            let pa = cornerPositions[ka], pb = cornerPositions[kb]
            let index = UInt32(result.positions.count)
            result.positions.append(pa + t * (pb - pa))
            edgeVertex[key] = index
            return index
        }

        // Aggiunge un triangolo orientandolo in modo che la normale punti lungo `direction`.
        func addTriangle(_ v0: UInt32, _ v1: UInt32, _ v2: UInt32, direction: SIMD3<Float>) {
            let p0 = result.positions[Int(v0)], p1 = result.positions[Int(v1)], p2 = result.positions[Int(v2)]
            let normal = simd_cross(p1 - p0, p2 - p0)
            result.indices.append(v0)
            if simd_dot(normal, direction) >= 0 {
                result.indices.append(v1); result.indices.append(v2)
            } else {
                result.indices.append(v2); result.indices.append(v1)
            }
        }

        for z in 0..<(nz - 1) {
            for y in 0..<(ny - 1) {
                for x in 0..<(nx - 1) {
                    let base = x + nx * (y + ny * z)
                    var minValue = UInt8.max, maxValue = UInt8.min
                    for k in 0..<8 {
                        let v = counts[base + offsets[k]]
                        if v < minValue { minValue = v }
                        if v > maxValue { maxValue = v }
                    }
                    // Cella tutta dentro o tutta fuori: niente superficie.
                    if maxValue < threshold || minValue >= threshold { continue }
                    cx = x; cy = y; cz = z
                    for k in 0..<8 {
                        ids[k] = base + offsets[k]
                        let o = cornerOffsets[k]
                        cornerPositions[k] = grid.position(cx + o.0, cy + o.1, cz + o.2)
                    }
                    for tet in tetrahedra {
                        var inside: [Int] = []
                        var outside: [Int] = []
                        inside.reserveCapacity(4)
                        outside.reserveCapacity(4)
                        for k in tet {
                            if counts[ids[k]] >= threshold { inside.append(k) } else { outside.append(k) }
                        }
                        if inside.isEmpty || outside.isEmpty { continue }
                        var insideCenter = SIMD3<Float>.zero
                        for k in inside { insideCenter += cornerPositions[k] }
                        insideCenter /= Float(inside.count)
                        var outsideCenter = SIMD3<Float>.zero
                        for k in outside { outsideCenter += cornerPositions[k] }
                        outsideCenter /= Float(outside.count)
                        let direction = outsideCenter - insideCenter

                        if inside.count == 1 || outside.count == 1 {
                            // Un angolo solo da una parte: un triangolo sui 3 spigoli che partono da lui.
                            let lone = inside.count == 1 ? inside[0] : outside[0]
                            let others = inside.count == 1 ? outside : inside
                            let v0 = vertexOnEdge(lone, others[0])
                            let v1 = vertexOnEdge(lone, others[1])
                            let v2 = vertexOnEdge(lone, others[2])
                            addTriangle(v0, v1, v2, direction: direction)
                        } else {
                            // 2 dentro e 2 fuori: quadrilatero (due triangoli).
                            let q0 = vertexOnEdge(inside[0], outside[0])
                            let q1 = vertexOnEdge(inside[0], outside[1])
                            let q2 = vertexOnEdge(inside[1], outside[1])
                            let q3 = vertexOnEdge(inside[1], outside[0])
                            addTriangle(q0, q1, q2, direction: direction)
                            addTriangle(q0, q2, q3, direction: direction)
                        }
                    }
                }
            }
        }
        return result
    }

    // MARK: - Pulizia e lisciatura della mesh

    /// Tiene solo il pezzo con più triangoli (componenti connesse per vertici condivisi).
    private static func largestComponent(_ mesh: TriMesh) -> TriMesh {
        let vertexCount = mesh.positions.count
        var parent = [Int32](repeating: 0, count: vertexCount)
        for i in 0..<vertexCount { parent[i] = Int32(i) }
        func find(_ start: Int) -> Int {
            var i = start
            while Int(parent[i]) != i {
                parent[i] = parent[Int(parent[i])]
                i = Int(parent[i])
            }
            return i
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[rb] = Int32(ra) }
        }
        for t in 0..<mesh.triangleCount {
            let a = Int(mesh.indices[t * 3]), b = Int(mesh.indices[t * 3 + 1]), c = Int(mesh.indices[t * 3 + 2])
            union(a, b)
            union(a, c)
        }
        var triangleCounts = [Int](repeating: 0, count: vertexCount)
        for t in 0..<mesh.triangleCount { triangleCounts[find(Int(mesh.indices[t * 3]))] += 1 }
        var bestRoot = 0
        for i in 0..<vertexCount where triangleCounts[i] > triangleCounts[bestRoot] { bestRoot = i }

        var remap = [Int32](repeating: -1, count: vertexCount)
        var result = TriMesh()
        for t in 0..<mesh.triangleCount where find(Int(mesh.indices[t * 3])) == bestRoot {
            for k in 0..<3 {
                let old = Int(mesh.indices[t * 3 + k])
                if remap[old] < 0 {
                    remap[old] = Int32(result.positions.count)
                    result.positions.append(mesh.positions[old])
                }
                result.indices.append(UInt32(remap[old]))
            }
        }
        return result
    }

    /// 10. Lisciatura di Taubin: un passo lambda e uno mu per iterazione, media dei vicini dagli spigoli.
    private static func taubinSmooth(_ mesh: inout TriMesh, iterations: Int, lambda: Float, mu: Float) {
        let n = mesh.positions.count
        // Mezzi spigoli in entrambe le direzioni, in formato CSR.
        var degree = [Int](repeating: 0, count: n + 1)
        for t in 0..<mesh.triangleCount {
            for k in 0..<3 {
                degree[Int(mesh.indices[t * 3 + k])] += 2
            }
        }
        var start = [Int](repeating: 0, count: n + 1)
        for i in 0..<n { start[i + 1] = start[i] + degree[i] }
        var fill = start
        var neighbors = [Int32](repeating: 0, count: start[n])
        for t in 0..<mesh.triangleCount {
            let tri = [Int(mesh.indices[t * 3]), Int(mesh.indices[t * 3 + 1]), Int(mesh.indices[t * 3 + 2])]
            for k in 0..<3 {
                let a = tri[k], b = tri[(k + 1) % 3]
                neighbors[fill[a]] = Int32(b); fill[a] += 1
                neighbors[fill[b]] = Int32(a); fill[b] += 1
            }
        }
        var current = mesh.positions
        var next = current
        func pass(_ factor: Float) {
            for i in 0..<n {
                let from = start[i], to = start[i + 1]
                if to == from { next[i] = current[i]; continue }
                var sum = SIMD3<Float>.zero
                for e in from..<to { sum += current[Int(neighbors[e])] }
                let average = sum / Float(to - from)
                next[i] = current[i] + factor * (average - current[i])
            }
            swap(&current, &next)
        }
        for _ in 0..<iterations {
            pass(lambda)
            pass(mu)
        }
        mesh.positions = current
    }

    // MARK: - STL

    /// STL binario: millimetri e Z in alto, (x, y, z) -> (x, -z, y). Normale per faccia.
    private static func writeSTL(_ mesh: TriMesh, name: String) throws -> URL {
        let count = mesh.triangleCount
        var bytes: [UInt8] = []
        bytes.reserveCapacity(84 + 50 * count)
        let header = Array("Borg does 3D - MeshRepair".utf8)
        bytes.append(contentsOf: header)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: 80 - header.count))
        append(UInt32(count), to: &bytes)

        func convert(_ p: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3<Float>(p.x, -p.z, p.y) * 1000
        }
        for t in 0..<count {
            let a = convert(mesh.positions[Int(mesh.indices[t * 3])])
            let b = convert(mesh.positions[Int(mesh.indices[t * 3 + 1])])
            let c = convert(mesh.positions[Int(mesh.indices[t * 3 + 2])])
            var normal = simd_cross(b - a, c - a)
            let length = simd_length(normal)
            normal = length > 0 && length.isFinite ? normal / length : .zero
            for v in [normal, a, b, c] {
                append(v.x, to: &bytes)
                append(v.y, to: &bytes)
                append(v.z, to: &bytes)
            }
            bytes.append(0)
            bytes.append(0)
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try? FileManager.default.removeItem(at: url)
            try Data(bytes).write(to: url, options: .atomic)
        } catch {
            throw RepairError.writeFailed(error.localizedDescription)
        }
        return url
    }

    private static func append(_ value: UInt32, to bytes: inout [UInt8]) {
        let v = value.littleEndian
        bytes.append(UInt8(truncatingIfNeeded: v))
        bytes.append(UInt8(truncatingIfNeeded: v >> 8))
        bytes.append(UInt8(truncatingIfNeeded: v >> 16))
        bytes.append(UInt8(truncatingIfNeeded: v >> 24))
    }

    private static func append(_ value: Float, to bytes: inout [UInt8]) {
        append(value.bitPattern, to: &bytes)
    }
}
