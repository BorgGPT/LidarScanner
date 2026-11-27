import ARKit
import simd

/// Fotogramma della camera tenuto per colorare la mesh: immagine RGB ridotta,
/// profondità del LiDAR (per scartare i punti nascosti) e parametri della camera.
struct ColorKeyframe {
    let worldToCamera: simd_float4x4
    let fx: Float, fy: Float, cx: Float, cy: Float // intrinseci già scalati a width x height
    let width: Int
    let height: Int
    let rgb: [UInt8]      // width * height * 3
    let depth: [Float]?   // width * height, metri (nil se il dispositivo non la dà)
}

enum ColorSampler {
    static let width = 256
    static let height = 192
    static let fallback = SIMD3<UInt8>(160, 160, 160)

    // MARK: - Fotogrammi

    /// Copia i dati dal fotogramma (senza tenere l'ARFrame, che bloccherebbe ARKit).
    static func makeKeyframe(from frame: ARFrame) -> ColorKeyframe? {
        let image = frame.capturedImage
        guard CVPixelBufferGetPlaneCount(image) == 2 else { return nil }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }

        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(image, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(image, 1) else { return nil }
        let srcW = CVPixelBufferGetWidthOfPlane(image, 0)
        let srcH = CVPixelBufferGetHeightOfPlane(image, 0)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
        let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
        let cPtr = cBase.assumingMemoryBound(to: UInt8.self)

        let w = width, h = height
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        // YCbCr 4:2:0 full range -> RGB (BT.601)
        for j in 0..<h {
            let sy = j * srcH / h
            for i in 0..<w {
                let sx = i * srcW / w
                let yValue = Float(yPtr[sy * yStride + sx])
                let c = (sy / 2) * cStride + (sx / 2) * 2
                let cb = Float(cPtr[c]) - 128
                let cr = Float(cPtr[c + 1]) - 128
                let o = (j * w + i) * 3
                rgb[o] = byte(yValue + 1.402 * cr)
                rgb[o + 1] = byte(yValue - 0.344136 * cb - 0.714136 * cr)
                rgb[o + 2] = byte(yValue + 1.772 * cb)
            }
        }

        var depth: [Float]?
        if let map = frame.sceneDepth?.depthMap,
           CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32 {
            CVPixelBufferLockBaseAddress(map, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
            if let base = CVPixelBufferGetBaseAddress(map) {
                let dw = CVPixelBufferGetWidth(map)
                let dh = CVPixelBufferGetHeight(map)
                let stride = CVPixelBufferGetBytesPerRow(map)
                var values = [Float](repeating: 0, count: w * h)
                for j in 0..<h {
                    let row = base.advanced(by: (j * dh / h) * stride).assumingMemoryBound(to: Float32.self)
                    for i in 0..<w {
                        values[j * w + i] = row[i * dw / w]
                    }
                }
                depth = values
            }
        }

        let camera = frame.camera
        let k = camera.intrinsics
        let scaleX = Float(w) / Float(camera.imageResolution.width)
        let scaleY = Float(h) / Float(camera.imageResolution.height)
        return ColorKeyframe(
            worldToCamera: camera.transform.inverse,
            fx: k.columns.0.x * scaleX, fy: k.columns.1.y * scaleY,
            cx: k.columns.2.x * scaleX, cy: k.columns.2.y * scaleY,
            width: w, height: h, rgb: rgb, depth: depth
        )
    }

    // MARK: - Colori dei vertici

    /// Un colore per ogni vertice (coordinate mondo ARKit), calcolato in parallelo.
    static func colors(for positions: [SIMD3<Float>], keyframes: [ColorKeyframe]) -> [SIMD3<UInt8>] {
        var result = [SIMD3<UInt8>](repeating: fallback, count: positions.count)
        guard !keyframes.isEmpty, !positions.isEmpty else { return result }

        let chunk = 4096
        let chunks = (positions.count + chunk - 1) / chunk
        result.withUnsafeMutableBufferPointer { buffer in
            guard let out = buffer.baseAddress else { return }
            DispatchQueue.concurrentPerform(iterations: chunks) { c in
                let start = c * chunk
                let end = min(start + chunk, positions.count)
                for i in start..<end {
                    if let color = sample(positions[i], keyframes) { out[i] = color }
                }
            }
        }
        return result
    }

    /// Media dei colori dai fotogrammi più recenti in cui il punto è visibile (massimo 4).
    private static func sample(_ point: SIMD3<Float>, _ keyframes: [ColorKeyframe]) -> SIMD3<UInt8>? {
        var sum = SIMD3<Float>(0, 0, 0)
        var count: Float = 0
        var index = keyframes.count - 1
        while index >= 0 {
            let frame = keyframes[index]
            index -= 1

            // Camera ARKit: x a destra, y in alto, guarda verso -z
            let c = frame.worldToCamera * SIMD4<Float>(point, 1)
            let z = -c.z
            guard z > 0.1 else { continue }
            let u = frame.fx * c.x / z + frame.cx
            let v = frame.fy * (-c.y) / z + frame.cy
            guard u >= 0, v >= 0 else { continue }
            let ui = Int(u), vi = Int(v)
            guard ui < frame.width, vi < frame.height else { continue }
            let pixel = vi * frame.width + ui

            if let depth = frame.depth {
                let measured = depth[pixel]
                if measured > 0, abs(measured - z) > 0.05 + 0.03 * z { continue } // punto coperto
            }

            let o = pixel * 3
            sum += SIMD3(Float(frame.rgb[o]), Float(frame.rgb[o + 1]), Float(frame.rgb[o + 2]))
            count += 1
            if count >= 4 { break }
        }
        guard count > 0 else { return nil }
        let mean = sum / count
        return SIMD3(byte(mean.x), byte(mean.y), byte(mean.z))
    }

    @inline(__always)
    private static func byte(_ value: Float) -> UInt8 {
        UInt8(max(0, min(255, value)))
    }
}
