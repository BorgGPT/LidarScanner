import ARKit
import Metal
import MetalKit
import RealityKit
import SwiftUI

/// Stessa disposizione di `FusionUniforms` in Fusion.metal (solo vettori da 16 byte).
struct FusionUniforms {
    var cameraToWorld: simd_float4x4
    var worldToCamera: simd_float4x4
    var depthIntrinsics: SIMD4<Float>
    var colorIntrinsics: SIMD4<Float>
    var gridOriginVoxel: SIMD4<Float>
    var gridDims: SIMD4<Int32>
    var params: SIMD4<Float>
    var counts: SIMD4<UInt32>
    var sizes: SIMD4<UInt32>
}

/// Stessa disposizione di `RenderUniforms` in Fusion.metal.
struct RenderUniforms {
    var viewProjection: simd_float4x4
    var lightDir: SIMD4<Float>
    var params: SIMD4<Float>
}

/// Modalità "HD": la mesh la costruisce l'app sulla GPU, fondendo a ogni fotogramma
/// la profondità del LiDAR in una griglia di voxel (TSDF), con i colori della camera.
/// Il disegno sopra la camera lo fa una MTKView trasparente sopra l'ARView.
@MainActor
final class FusionController: NSObject, ObservableObject, ARSessionDelegate, MTKViewDelegate {
    // Parametri della griglia
    static let voxelSize: Float = 0.015                       // 1,5 cm
    static let blockVoxels = 8
    static let gridBlocks = SIMD3<Int32>(134, 67, 134)         // circa 16 x 8 x 16 m intorno al punto di partenza
    static let maxBlocks = 40_000                              // circa 164 MB di voxel
    static let maxVisible = 16_384
    static let maxVertices = 2_400_000                         // 800.000 triangoli
    static let truncation: Float = 0.05
    static let maxWeight: Float = 64
    static let minDepth: Float = 0.15
    static let maxDepth: Float = 4.0
    static let minConfidence: UInt32 = 1                       // 0 bassa, 1 media, 2 alta
    static let vertexStride = 28
    static let voxelStride = 8

    static var isSupported: Bool {
        ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) && MTLCreateSystemDefaultDevice() != nil
    }

    let arView = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
    let meshView: MTKView

    @Published var isScanning = false
    @Published var showMesh = true
    @Published private(set) var blockCount = 0
    @Published private(set) var triangleCount = 0
    @Published private(set) var memoryFull = false
    @Published var trackingMessage = ""
    @Published var isExporting = false
    @Published var exportedFile: ExportedFile?
    @Published var errorMessage: String?

    private let device: MTLDevice?
    private var queue: MTLCommandQueue?
    private var allocatePipeline: MTLComputePipelineState?
    private var preparePipeline: MTLComputePipelineState?
    private var integratePipeline: MTLComputePipelineState?
    private var meshPipeline: MTLComputePipelineState?
    private var renderPipeline: MTLRenderPipelineState?
    private var depthState: MTLDepthStencilState?
    private var textureCache: CVMetalTextureCache?

    private var blockIndexBuffer: MTLBuffer?
    private var blockCoordsBuffer: MTLBuffer?
    private var voxelBuffer: MTLBuffer?
    private var countersBuffer: MTLBuffer?
    private var blockFrameBuffer: MTLBuffer?
    private var visibleBuffer: MTLBuffer?
    private var argsBuffer: MTLBuffer?
    private var vertexBuffers: [MTLBuffer] = []
    private var vertexCountBuffers: [MTLBuffer] = []

    private var isPrepared = false
    private var frontIndex = 0
    private var frontVertexCount = 0
    private var frameId: UInt32 = 0
    private var integrationsInFlight = 0
    private var meshingInFlight = false
    private var dirty = false
    private var lastMeshTime: CFTimeInterval = 0

    override init() {
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        meshView = MTKView(frame: .zero, device: device)
        super.init()

        arView.session.delegate = self // delegateQueue nil = main queue
        arView.renderOptions.insert(.disableMotionBlur)

        meshView.colorPixelFormat = .bgra8Unorm
        meshView.depthStencilPixelFormat = .depth32Float
        meshView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        meshView.isOpaque = false
        meshView.backgroundColor = .clear
        meshView.layer.isOpaque = false
        meshView.isUserInteractionEnabled = false
        meshView.preferredFramesPerSecond = 30
        meshView.delegate = self
    }

    // MARK: - Preparazione (la prima volta che si entra nella modalità)

    private func prepareIfNeeded() -> Bool {
        if isPrepared { return true }
        guard let device else {
            errorMessage = "Metal non disponibile su questo dispositivo."
            return false
        }
        do {
            guard let library = device.makeDefaultLibrary() else {
                throw FusionError.message("Shader Metal non trovati nell'app.")
            }
            func compute(_ name: String) throws -> MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else {
                    throw FusionError.message("Funzione Metal mancante: \(name)")
                }
                return try device.makeComputePipelineState(function: function)
            }
            allocatePipeline = try compute("allocateBlocks")
            preparePipeline = try compute("prepareArgs")
            integratePipeline = try compute("integrate")
            meshPipeline = try compute("extractMesh")

            let render = MTLRenderPipelineDescriptor()
            render.vertexFunction = library.makeFunction(name: "meshVertex")
            render.fragmentFunction = library.makeFunction(name: "meshFragment")
            render.colorAttachments[0].pixelFormat = meshView.colorPixelFormat
            render.colorAttachments[0].isBlendingEnabled = true
            render.colorAttachments[0].rgbBlendOperation = .add
            render.colorAttachments[0].alphaBlendOperation = .add
            render.colorAttachments[0].sourceRGBBlendFactor = .one
            render.colorAttachments[0].sourceAlphaBlendFactor = .one
            render.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            render.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            render.depthAttachmentPixelFormat = meshView.depthStencilPixelFormat
            renderPipeline = try device.makeRenderPipelineState(descriptor: render)

            let depthDescriptor = MTLDepthStencilDescriptor()
            depthDescriptor.depthCompareFunction = .less
            depthDescriptor.isDepthWriteEnabled = true
            depthState = device.makeDepthStencilState(descriptor: depthDescriptor)

            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
            textureCache = cache

            let dims = Self.gridBlocks
            let gridCount = Int(dims.x) * Int(dims.y) * Int(dims.z)
            func buffer(_ length: Int) throws -> MTLBuffer {
                guard let b = device.makeBuffer(length: length, options: .storageModeShared) else {
                    throw FusionError.message("Memoria insufficiente per la griglia.")
                }
                return b
            }
            blockIndexBuffer = try buffer(gridCount * 4)
            blockCoordsBuffer = try buffer(Self.maxBlocks * 16)
            voxelBuffer = try buffer(Self.maxBlocks * Self.blockVoxels * Self.blockVoxels * Self.blockVoxels * Self.voxelStride)
            countersBuffer = try buffer(16)
            blockFrameBuffer = try buffer(Self.maxBlocks * 4)
            visibleBuffer = try buffer(Self.maxVisible * 4)
            argsBuffer = try buffer(32)
            vertexBuffers = [try buffer(Self.maxVertices * Self.vertexStride),
                             try buffer(Self.maxVertices * Self.vertexStride)]
            vertexCountBuffers = [try buffer(4), try buffer(4)]

            queue = device.makeCommandQueue()
            guard queue != nil, textureCache != nil else {
                throw FusionError.message("Impossibile preparare la GPU.")
            }
        } catch {
            errorMessage = "Modalità HD non disponibile: \(error.localizedDescription)"
            return false
        }
        isPrepared = true
        clearGrid()
        return true
    }

    private enum FusionError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let text): return text }
        }
    }

    /// Svuota la griglia sulla GPU (nella stessa coda: avviene dopo il lavoro già inviato).
    private func clearGrid() {
        guard let queue, let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder(),
              let blockIndex = blockIndexBuffer, let voxels = voxelBuffer, let counters = countersBuffer,
              let blockFrame = blockFrameBuffer else { return }
        blit.fill(buffer: blockIndex, range: 0..<blockIndex.length, value: 0xFF)   // -1 = libero
        blit.fill(buffer: blockFrame, range: 0..<blockFrame.length, value: 0xFF)
        blit.fill(buffer: voxels, range: 0..<voxels.length, value: 0)
        blit.fill(buffer: counters, range: 0..<counters.length, value: 0)
        for b in vertexCountBuffers { blit.fill(buffer: b, range: 0..<b.length, value: 0) }
        blit.endEncoding()
        cb.commit()

        frontVertexCount = 0
        triangleCount = 0
        blockCount = 0
        memoryFull = false
        dirty = false
    }

    private func makeConfiguration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        config.frameSemantics = [.sceneDepth]
        config.environmentTexturing = .none
        return config
    }

    // MARK: - Comandi

    func start() {
        guard Self.isSupported, prepareIfNeeded() else { return }
        arView.session.run(makeConfiguration())
        isScanning = true
    }

    func pause() {
        guard isScanning else { return }
        arView.session.pause()
        isScanning = false
        scheduleMeshing(force: true)
    }

    func toggleScanning() {
        isScanning ? pause() : start()
    }

    func reset() {
        guard prepareIfNeeded() else { return }
        clearGrid()
        arView.session.run(makeConfiguration(), options: [.resetTracking, .removeExistingAnchors])
        isScanning = true
    }

    func export(format: ExportFormat) {
        guard frontVertexCount > 0, vertexBuffers.count == 2 else {
            errorMessage = "Nessuna mesh da esportare: scansiona prima qualcosa."
            return
        }
        let count = frontVertexCount
        let stride = Self.vertexStride
        let data = Data(bytes: vertexBuffers[frontIndex].contents(), count: count * stride)
        isExporting = true
        Task.detached(priority: .userInitiated) {
            do {
                let mesh = MeshExporter.weld(data, vertexCount: count, stride: stride)
                let url = try MeshExporter.write(mesh, format: format, prefix: "ScanHD")
                await MainActor.run {
                    self.isExporting = false
                    self.exportedFile = ExportedFile(url: url)
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    self.errorMessage = "Export fallito: \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - Fusione di un fotogramma

    private func makeTexture(_ pixelBuffer: CVPixelBuffer, _ format: MTLPixelFormat,
                             plane: Int) -> (CVMetalTexture, MTLTexture)? {
        guard let cache = textureCache else { return nil }
        let planar = CVPixelBufferIsPlanar(pixelBuffer)
        let width = planar ? CVPixelBufferGetWidthOfPlane(pixelBuffer, plane) : CVPixelBufferGetWidth(pixelBuffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(pixelBuffer, plane) : CVPixelBufferGetHeight(pixelBuffer)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixelBuffer, nil, format,
                                                               width, height, plane, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture,
              let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        return (cvTexture, texture)
    }

    private func baseUniforms() -> FusionUniforms {
        let dims = Self.gridBlocks
        let blockSize = Self.voxelSize * Float(Self.blockVoxels)
        let origin = -SIMD3<Float>(Float(dims.x), Float(dims.y), Float(dims.z)) * blockSize / 2
        return FusionUniforms(
            cameraToWorld: matrix_identity_float4x4,
            worldToCamera: matrix_identity_float4x4,
            depthIntrinsics: .zero,
            colorIntrinsics: .zero,
            gridOriginVoxel: SIMD4(origin, Self.voxelSize),
            gridDims: SIMD4(dims, 0),
            params: SIMD4(Self.truncation, Self.maxWeight, Self.minDepth, Self.maxDepth),
            counts: SIMD4(frameId, UInt32(Self.maxBlocks), UInt32(Self.maxVisible), UInt32(Self.maxVertices)),
            sizes: SIMD4(0, 0, Self.minConfidence, 0)
        )
    }

    private func process(_ frame: ARFrame) {
        guard isScanning, isPrepared, integrationsInFlight < 2 else { return }
        guard case .normal = frame.camera.trackingState else { return }
        guard let sceneDepth = frame.sceneDepth, let confidenceMap = sceneDepth.confidenceMap else { return }
        guard let queue, let allocate = allocatePipeline, let prepare = preparePipeline,
              let integrateState = integratePipeline,
              let blockIndex = blockIndexBuffer, let blockCoords = blockCoordsBuffer, let voxels = voxelBuffer,
              let counters = countersBuffer, let blockFrame = blockFrameBuffer, let visible = visibleBuffer,
              let args = argsBuffer else { return }
        guard let depthTex = makeTexture(sceneDepth.depthMap, .r32Float, plane: 0),
              let confTex = makeTexture(confidenceMap, .r8Uint, plane: 0),
              let lumaTex = makeTexture(frame.capturedImage, .r8Unorm, plane: 0),
              let chromaTex = makeTexture(frame.capturedImage, .rg8Unorm, plane: 1) else { return }

        frameId &+= 1
        if frameId == UInt32.max { frameId = 1 }

        let camera = frame.camera
        let resolution = camera.imageResolution
        let k = camera.intrinsics
        let depthW = depthTex.1.width, depthH = depthTex.1.height
        let sx = Float(depthW) / Float(resolution.width)
        let sy = Float(depthH) / Float(resolution.height)

        var u = baseUniforms()
        u.cameraToWorld = camera.transform
        u.worldToCamera = camera.transform.inverse
        u.depthIntrinsics = SIMD4(k.columns.0.x * sx, k.columns.1.y * sy, k.columns.2.x * sx, k.columns.2.y * sy)
        u.colorIntrinsics = SIMD4(k.columns.0.x / Float(resolution.width), k.columns.1.y / Float(resolution.height),
                                  k.columns.2.x / Float(resolution.width), k.columns.2.y / Float(resolution.height))
        u.sizes = SIMD4(UInt32(depthW), UInt32(depthH), Self.minConfidence, 0)

        guard let cb = queue.makeCommandBuffer() else { return }

        // azzera il contatore dei blocchi visibili
        if let blit = cb.makeBlitCommandEncoder() {
            blit.fill(buffer: counters, range: 4..<8, value: 0)
            blit.endEncoding()
        }

        guard let enc = cb.makeComputeCommandEncoder() else { return }
        let uniformLength = MemoryLayout<FusionUniforms>.stride

        enc.setComputePipelineState(allocate)
        enc.setTexture(depthTex.1, index: 0)
        enc.setTexture(confTex.1, index: 1)
        enc.setBytes(&u, length: uniformLength, index: 0)
        enc.setBuffer(blockIndex, offset: 0, index: 1)
        enc.setBuffer(blockCoords, offset: 0, index: 2)
        enc.setBuffer(counters, offset: 0, index: 3)
        enc.setBuffer(blockFrame, offset: 0, index: 4)
        enc.setBuffer(visible, offset: 0, index: 5)
        enc.dispatchThreads(MTLSize(width: depthW, height: depthH, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))

        enc.setComputePipelineState(prepare)
        enc.setBuffer(counters, offset: 0, index: 0)
        enc.setBuffer(args, offset: 0, index: 1)
        enc.setBytes(&u, length: uniformLength, index: 2)
        enc.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))

        enc.setComputePipelineState(integrateState)
        enc.setTexture(depthTex.1, index: 0)
        enc.setTexture(confTex.1, index: 1)
        enc.setTexture(lumaTex.1, index: 2)
        enc.setTexture(chromaTex.1, index: 3)
        enc.setBytes(&u, length: uniformLength, index: 0)
        enc.setBuffer(blockCoords, offset: 0, index: 1)
        enc.setBuffer(visible, offset: 0, index: 2)
        enc.setBuffer(voxels, offset: 0, index: 3)
        enc.dispatchThreadgroups(indirectBuffer: args, indirectBufferOffset: 0,
                                 threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        enc.endEncoding()

        // le texture della camera devono restare vive finché la GPU non ha finito
        let keepAlive = [depthTex.0, confTex.0, lumaTex.0, chromaTex.0]
        cb.addCompletedHandler { [weak self] _ in
            _ = keepAlive
            Task { @MainActor in self?.integrationFinished() }
        }
        integrationsInFlight += 1
        dirty = true
        cb.commit()
    }

    private func integrationFinished() {
        integrationsInFlight -= 1
        if let counters = countersBuffer {
            let values = counters.contents().assumingMemoryBound(to: Int32.self)
            let allocated = min(Int(values[0]), Self.maxBlocks)
            if allocated != blockCount { blockCount = allocated }
            let full = values[2] != 0
            if full != memoryFull { memoryFull = full }
        }
        scheduleMeshing()
    }

    // MARK: - Estrazione della superficie

    private func scheduleMeshing(force: Bool = false) {
        guard isPrepared, !meshingInFlight else { return }
        let now = CACurrentMediaTime()
        guard force || (dirty && now - lastMeshTime > 0.4) else { return }
        guard let queue, let prepare = preparePipeline, let meshState = meshPipeline,
              let blockIndex = blockIndexBuffer, let blockCoords = blockCoordsBuffer, let voxels = voxelBuffer,
              let counters = countersBuffer, let args = argsBuffer, vertexBuffers.count == 2,
              let cb = queue.makeCommandBuffer() else { return }

        dirty = false
        lastMeshTime = now
        meshingInFlight = true
        let back = 1 - frontIndex

        if let blit = cb.makeBlitCommandEncoder() {
            blit.fill(buffer: vertexCountBuffers[back], range: 0..<4, value: 0)
            blit.endEncoding()
        }

        guard let enc = cb.makeComputeCommandEncoder() else {
            meshingInFlight = false
            return
        }
        var u = baseUniforms()
        let uniformLength = MemoryLayout<FusionUniforms>.stride

        enc.setComputePipelineState(prepare)
        enc.setBuffer(counters, offset: 0, index: 0)
        enc.setBuffer(args, offset: 0, index: 1)
        enc.setBytes(&u, length: uniformLength, index: 2)
        enc.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))

        enc.setComputePipelineState(meshState)
        enc.setBytes(&u, length: uniformLength, index: 0)
        enc.setBuffer(blockIndex, offset: 0, index: 1)
        enc.setBuffer(blockCoords, offset: 0, index: 2)
        enc.setBuffer(voxels, offset: 0, index: 3)
        enc.setBuffer(vertexBuffers[back], offset: 0, index: 4)
        enc.setBuffer(vertexCountBuffers[back], offset: 0, index: 5)
        enc.dispatchThreadgroups(indirectBuffer: args, indirectBufferOffset: 12,
                                 threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        enc.endEncoding()

        cb.addCompletedHandler { [weak self] _ in
            Task { @MainActor in self?.meshingFinished(back) }
        }
        cb.commit()
    }

    private func meshingFinished(_ back: Int) {
        meshingInFlight = false
        let raw = Int(vertexCountBuffers[back].contents().assumingMemoryBound(to: Int32.self).pointee)
        let count = min(max(raw, 0), Self.maxVertices) / 3 * 3
        frontIndex = back
        frontVertexCount = count
        triangleCount = count / 3
        if raw > Self.maxVertices { memoryFull = true }
        if dirty { scheduleMeshing() }
    }

    // MARK: - Disegno

    private func render(in view: MTKView) {
        guard isPrepared, let queue, let pipeline = renderPipeline,
              let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let cb = queue.makeCommandBuffer(),
              let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }

        if showMesh, frontVertexCount > 0, vertexBuffers.count == 2, let frame = arView.session.currentFrame {
            let size = view.bounds.size
            let projection = frame.camera.projectionMatrix(for: .portrait, viewportSize: size, zNear: 0.02, zFar: 30)
            let viewMatrix = frame.camera.viewMatrix(for: .portrait)
            let light = simd_normalize(SIMD3<Float>(0.3, 0.8, 0.5))
            var r = RenderUniforms(viewProjection: projection * viewMatrix,
                                   lightDir: SIMD4(light, 0),
                                   params: SIMD4(0.85, 0, 0, 0))
            enc.setRenderPipelineState(pipeline)
            enc.setDepthStencilState(depthState)
            enc.setVertexBuffer(vertexBuffers[frontIndex], offset: 0, index: 0)
            enc.setVertexBytes(&r, length: MemoryLayout<RenderUniforms>.stride, index: 1)
            enc.setFragmentBytes(&r, length: MemoryLayout<RenderUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: frontVertexCount)
        }
        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }

    // MARK: - MTKViewDelegate (chiamato sul main thread)

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated { self.render(in: view) }
    }

    // MARK: - ARSessionDelegate (chiamato sulla main queue)

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        MainActor.assumeIsolated { self.process(frame) }
    }

    nonisolated func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        let state = camera.trackingState
        MainActor.assumeIsolated { self.trackingMessage = trackingText(for: state) }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        MainActor.assumeIsolated {
            self.isScanning = false
            self.errorMessage = message
        }
    }
}

/// ARView (camera) con sopra la MTKView trasparente della mesh.
struct FusionViewContainer: UIViewRepresentable {
    let arView: ARView
    let meshView: MTKView

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        for view in [arView, meshView] as [UIView] {
            view.frame = container.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(view)
        }
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
